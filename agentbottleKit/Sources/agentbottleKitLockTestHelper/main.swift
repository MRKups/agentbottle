import AgentBottleContracts
import AgentBottleStorage
import Darwin
import Foundation

@main
struct LeaseChild {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard arguments.count == 3,
              let workspaceID = UUID(uuidString: arguments[2]) else {
            exit(2)
        }

        let service = AdvisoryLockService(lockDirectory: URL(fileURLWithPath: arguments[1], isDirectory: true))

        do {
            let lease = try service.acquireWorkspaceLease(for: workspaceID)
            switch arguments[0] {
            case "assert-contended":
                lease.release()
                exit(3)
            case "acquire-then-exit":
                withExtendedLifetime(lease) {
                    exit(0)
                }
            default:
                lease.release()
                exit(2)
            }
        } catch let error as AdvisoryLockError where error.kind == .contended {
            if arguments[0] == "assert-contended" {
                exit(17)
            }
            exit(4)
        } catch {
            exit(5)
        }
    }
}
