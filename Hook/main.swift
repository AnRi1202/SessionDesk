import Foundation
import Darwin

// Claude Code・Codex のフックから呼ばれる受け口。
// 何があっても数秒以内に exit 0 で終わり、stdout には何も書かない（フック元の CLI を止めない）。
signal(SIGALRM) { _ in _exit(0) }
signal(SIGPIPE,SIG_IGN)
alarm(3)

let environment = ProcessInfo.processInfo.environment
guard environment["SESSION_DESK_INTERNAL_MONITOR"] != "1" else { exit(0) }
let arguments = Array(CommandLine.arguments.dropFirst())

var input = Data()
if arguments.first != "codex-notify", isatty(STDIN_FILENO) == 0 {
    var buffer = [UInt8](repeating:0,count:65536)
    while input.count <= HookEvents.inputLimit {
        let count = read(STDIN_FILENO,&buffer,buffer.count)
        if count <= 0 { break }
        input.append(buffer,count:count)
    }
}
let directory = environment["SESSION_DESK_HOOK_DIR"].map { URL(fileURLWithPath:$0,isDirectory:true) }
    ?? HookEvents.directory(home:FileManager.default.homeDirectoryForCurrentUser)
if let event = HookEvents.parse(arguments:arguments,input:input) {
    HookEvents.append(event,to:directory)
}
exit(0)
