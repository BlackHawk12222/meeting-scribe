// SelfTestGitHubPrivate.swift
// Targeted check: GitHub notes are only uploaded when the repo is confirmed private.
// Pure function, made-up responses; no network, no token.

import Foundation

extension SelfTest {
    static func gitHubPrivateTest() -> ([String: Any], [String]) {
        var fail: [String] = []
        func refused(_ status: Int, _ body: String, rateLimited: Bool = false) -> GitHubSync.SyncError? {
            GitHubSync.uploadRefusal(status: status, rateLimited: rateLimited, body: Data(body.utf8), repo: "sample/notes")
        }
        func needsUser(_ e: GitHubSync.SyncError?) -> Bool { if case .needsUser = e { return true }; return false }

        if refused(200, #"{"private": true}"#) != nil { fail.append("github: a private repo was refused") }
        if !needsUser(refused(200, #"{"private": false}"#)) { fail.append("github: a public repo wasn't refused") }
        if refused(200, "{}") == nil { fail.append("github: an answer without 'private' was accepted") }
        if refused(500, "") == nil { fail.append("github: a server error was accepted") }
        if !needsUser(refused(404, "")) { fail.append("github: missing repo not explained") }
        if needsUser(refused(403, "", rateLimited: true)) { fail.append("github: a rate limit asked the user to fix the token") }

        log("github private repo: \(fail.isEmpty ? "PASS" : "FAIL \(fail)")")
        return (["ok": fail.isEmpty], fail)
    }
}
