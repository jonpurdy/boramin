import Foundation

@main
struct AppUpdateTests {
    static func main() {
        func check(_ json: String) -> String? {
            AppUpdate.available(in: Data(json.utf8), installedVersion: "0.8.3")?.availableVersion
        }

        precondition(check(#"{"tag_name":"v0.8.10"}"#) == "0.8.10")
        precondition(check(#"{"tag_name":"v0.8.3"}"#) == nil)
        precondition(check(#"{"tag_name":"v0.8.2"}"#) == nil)
        precondition(check(#"{"tag_name":"v0.9.0-beta"}"#) == nil)
        precondition(check(#"{"message":"Not Found"}"#) == nil)
        precondition(!AppUpdate.isNewer("0.8", than: "0.8.0"))
        print("App update tests passed")
    }
}
