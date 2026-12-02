"""Run representative scanner checks in a synthetic Git working tree."""
import csv
from io import StringIO
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory

root = Path(__file__).resolve().parents[2]
scanner = root / "Scripts/audit-design-system.py"

baseline = r'''
// Text examples: Image(systemName: "comment")
/* A nested /* Color(white: 0.2) */ comment: NSFont.systemFont(ofSize: 12) */
let raw = #"Image(systemName: "raw")"#
let interpolated = "Before \(String("Color(white: 0.5)")) After"
let literal = """
Color(red: 0.3, green: 0.3, blue: 0.3)
Label("sample", systemImage: "string")
"""
let regex = #/Color(white: 0.4)/#
let escapedRegex = #/escaped\/#Color(white: 0.2)/#
let escapedMultiHashRegex = ##/escaped\/##Color(white: 0.2)/##
let closedRegex = #/escaped\\/#
let baseIcon = Label("real",
    systemImage: "circle")
let blue = Color(
    red: 0.4, green: 0.5, blue: 0.6)
let fixed = Font.system(size: 12)
let adaptive = NSFont.systemFont(ofSize: size, weight: .medium)
let native = Label("real") { someFunction(systemImage: "argument") }
let expression = Color(white: 0.4 + adjustment)
'''
with TemporaryDirectory(prefix="zivvi-audit-test-") as folder:
    fixture = Path(folder)
    (fixture / "Scripts").mkdir()
    (fixture / "Zivvi/Features/Example").mkdir(parents=True)
    (fixture / "Zivvi/DesignSystem").mkdir(parents=True)
    (fixture / "Tests").mkdir()
    shutil.copyfile(scanner, fixture / "Scripts/audit-design-system.py")
    tracked = fixture / "Zivvi/Features/Example/View.swift"
    tracked.write_text(baseline)
    (fixture / "Zivvi/DesignSystem/LightningIcons.swift").write_text(
        "Image(systemName: fallbackSystemName)\n"
    )
    (fixture / "Zivvi/Features/Example/Generated.g.swift").write_text(
        'Image(systemName: "Generated")\n'
    )
    (fixture / "Tests/Fixture.swift").write_text(
        "let font = NSFont.systemFont(ofSize: 19)\n"
    )

    def invoke(args, **kwargs):
        return subprocess.run(args, cwd=fixture, text=True, capture_output=True, **kwargs)

    def git(*args):
        return invoke(["git", "-c", "core.hooksPath=/dev/null", *args], check=True)

    invocation = ["python3", "Scripts/audit-design-system.py"]
    git("init", "-q")
    git("add", ".")
    git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "base")

    def audit(*args):
        result = invoke(invocation + list(args), check=True)
        return list(csv.DictReader(StringIO(result.stdout), delimiter="\t"))

    before = audit()
    assert len(before) == 4 and {row["status"] for row in before} == {"existing"}
    icon = next(row for row in before if row["assessment"] == "review" and row["rule"] == "system-icon")
    assert baseline.splitlines()[int(icon["line"]) - 1].strip().startswith("systemImage:")
    assert sum(row["assessment"] == "known" for row in before) == 1

    tracked.write_text(
        "\n\n" + baseline.replace("green: 0.5", "green: 0.8")
        + 'let duplicate = Label("duplicate", systemImage: "circle")\n'
        + "let extra = NSFont.monospacedDigitSystemFont(ofSize: 8, weight: .regular)\n"
    )
    after = audit("--baseline", "HEAD", "Zivvi/Features")
    assert len(after) == 5
    assert sorted((row["status"], row["rule"]) for row in after) == sorted([
        ("existing", "system-icon"), ("existing", "fixed-font"),
        ("new", "literal-color"), ("new", "system-icon"), ("new", "fixed-font"),
    ])
    assert len(audit("Zivvi/Features/Example/View.swift")) == 5

    tracked.write_text('let addedIcon = Label("duplicate", systemImage: "circle")\n' + baseline)
    duplicated = [row for row in audit() if row["assessment"] == "review" and row["rule"] == "system-icon"]
    assert [(row["line"], row["status"]) for row in duplicated] == [
        ("1", "new"), (str(int(icon["line"]) + 1), "existing")
    ]

    tracked.write_text(baseline.replace('systemImage: "circle"', 'systemImage: /* same literal */ "circle"'))
    assert {row["status"] for row in audit()} == {"existing"}

    commented = baseline.replace('systemImage: "circle"', 'systemImage:/* inline */"circle"')
    tracked.write_text('let addedIcon = Label("duplicate", systemImage: "circle")\n' + commented)
    combined = [row for row in audit() if row["assessment"] == "review" and row["rule"] == "system-icon"]
    assert [(row["line"], row["status"]) for row in combined] == [
        ("1", "new"), (str(int(icon["line"]) + 1), "existing")
    ]
    assert invoke(invocation + ["Tests"]).returncode == 2
    assert invoke(invocation + ["--baseline", "nonexistent-revision"]).returncode == 2
    assert invoke(invocation + ["Zivvi/NotARealPath"]).returncode == 2

    numerics = fixture / "Zivvi/Features/Example/Numerics.swift"
    numerics.write_text(
        "let decimal = Font.system(size: 1.6e1)\n"
        "let separator = Font.system(size: 1_6)\n"
        "let hexadecimal = Font.system(size: 0x10)\n"
        "let binary = Font.system(size: 0b10000)\n"
        "let octal = Font.system(size: 0o20)\n"
        "let hexadecimalFloat = Font.system(size: 0x1.8p+3)\n"
        "let shades = [Color(white: 0.4e0), Color(white: 0.5_0), Color(white: 0x1p-1)]\n"
        "let expression = Color(white: 0.4e0 + adjustment)\n"
        "let calculatedSize = Font.system(size: 1_6 + adjustment)\n"
    )
    candidates = audit("Zivvi/Features/Example/Numerics.swift")
    assert all(row["status"] == "new" for row in candidates)
    assert [(int(row["line"]), row["rule"]) for row in candidates] == [
        *((line, "fixed-font") for line in range(1, 7)),
        *((7, "literal-color") for _ in range(3)),
    ]

print("PASS: lexical masking, multiline locations, scoped paths, baseline changes/duplicates, and exit codes")
