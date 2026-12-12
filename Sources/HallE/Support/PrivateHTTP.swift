import Foundation

/// The transport for every request that can carry meeting content: provider
/// transcripts, calendar bodies, AI prompts and the OAuth token exchange.
///
/// `URLSession.shared` carries the process-default `URLCache`, which persists
/// GET response bodies under `~/Library/Caches/<bundle id>/`. A Speechmatics
/// transcript is fetched with a GET, so whole transcripts landed there
/// verbatim — outside the 0700 directories Imba-Context manages, and outside every
/// path that deletes a recording or clears the calendar cache. This session
/// caches nothing, in memory or on disk.
enum PrivateHTTP {
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }()

    /// Empties this app's own response cache, which earlier builds filled
    /// through `URLSession.shared`. `URLCache` has no host-scoped removal, so
    /// the whole of Imba-Context's own cache goes; nothing Imba-Context needs lives there,
    /// and no other app's cache is reachable from here.
    static func purgeSharedResponseCache(_ cache: URLCache = .shared) {
        cache.removeAllCachedResponses()
    }
}
