import Foundation

enum SelfTestBetaChannel {
    static func run() -> ([String: Bool], [String]) {
        let tag = "v0.9.3.0-beta.1"
        let checks = [
            "beta_is_opt_in_parsed_as_pre_release": UpdateChannel.Tag(tag, prerelease: true)?.beta == 1 &&
                UpdateChannel.Tag(tag, prerelease: false) == nil,
            "older_stable_does_not_downgrade_beta": !UpdateChannel.isNewer(tag: "v0.9.2.0", beta: nil, installed: "0.9.3.0", installedBeta: 1),
            "later_beta_is_offered": UpdateChannel.isNewer(tag: "v0.9.3.0-beta.2", beta: 2, installed: "0.9.3.0", installedBeta: 1),
            "current_beta_not_reoffered": !UpdateChannel.isNewer(tag: tag, beta: 1, installed: "0.9.3.0", installedBeta: 1),
            "stable_wins_same_version": UpdateChannel.isNewer(tag: "v0.9.3.0", beta: nil, installed: "0.9.3.0", installedBeta: 1) &&
                !UpdateChannel.isNewer(tag: tag, beta: 1, installed: "0.9.3.0", installedBeta: nil),
            "alpha_unexpected_tags_and_empty_rejected": UpdateChannel.Tag("v0.9.3.0-alpha.1", prerelease: true) == nil &&
                UpdateChannel.Tag("v", prerelease: false) == nil && UpdateChannel.Tag("v0.9.3.0-beta.0", prerelease: true) == nil,
            "beta_assets_bound_to_repo_and_tag": UpdateChannel.assetIsAllowed(
                url: URL(string: "https://github.com/BlackHawk12222/meeting-scribe/releases/download/\(tag)/Scribe.zip")!, tag: tag, name: "Scribe.zip") &&
                !UpdateChannel.assetIsAllowed(
                url: URL(string: "https://github.com/SomeoneElse/meeting-scribe/releases/download/\(tag)/Scribe.zip")!, tag: tag, name: "Scribe.zip") &&
                !UpdateChannel.assetIsAllowed(
                url: URL(string: "http://github.com/BlackHawk12222/meeting-scribe/releases/download/\(tag)/Scribe.zip")!, tag: tag, name: "Scribe.zip")
        ]
        for key in checks.keys.sorted() { print("beta_channel \(key): \(checks[key] == true ? "PASS" : "FAIL")") }
        return (checks, checks.keys.sorted().filter { checks[$0] != true }.map { "beta_channel \($0)" })
    }
}
