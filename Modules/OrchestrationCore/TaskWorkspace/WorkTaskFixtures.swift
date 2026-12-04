import Foundation

/// A deterministic, offline fixture for previews and integration tests. Each state
/// is produced by the same commands as production and carries inspectable provenance.
public enum WorkTaskFixtures {
    public static let projectID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
    public static let taskID = UUID(uuidString: "00000000-0000-4000-8000-000000000002")!
    public static let firstPhaseID = UUID(uuidString: "00000000-0000-4000-8000-000000000003")!
    public static let secondPhaseID = UUID(uuidString: "00000000-0000-4000-8000-000000000004")!

    public static func requests(parallel: Bool) -> [WorkRequest] {
        let task = WorkContext(projectID: projectID, taskID: taskID)
        let phases = parallel ? [
            WorkPhaseSeed(id: firstPhaseID, plan: .init("离线读取", goal: "读取已保存的历史", requirement: "确认引用可读取")),
            WorkPhaseSeed(id: secondPhaseID, plan: .init("恢复写入", goal: "核对上次提交"))
        ] : []
        var commands: [(WorkContext, WorkCommand)] = [(task, .create(.init("历史接续", goal: "恢复项目工作"), phases: phases, links: []))]
        if parallel {
            commands.append((task, .start))
            for phase in phases {
                commands.append((.init(projectID: projectID, taskID: taskID, phaseID: phase.id), .start))
            }
        }
        return commands.enumerated().map { index, pair in
            WorkRequest(pair.1, target: pair.0, expectedRevision: index,
                        operationID: UUID(uuidString: "00000000-0000-4000-8000-00000000001" + String(index))!,
                        reason: "Synthetic preview")
        }
    }

    public static func snapshot(parallel: Bool) throws -> WorkTask {
        var task: WorkTask?
        for request in requests(parallel: parallel) {
            task = try WorkTask.applying(request, to: task, author: .localUser, date: Date(timeIntervalSince1970: 0))
        }
        guard let task else { throw WorkRefusal.missing }
        return task
    }
}
