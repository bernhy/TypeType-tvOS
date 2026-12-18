import Foundation

/// Go /api/sponsorblock/segments supplies the cached result. Availability is
/// independent of an empty segment list (a video can have no annotations).
struct TVSponsorBlockSegmentsResponse: Decodable {
    let segments: [TVSponsorBlockSegment]
    let available: Bool
}
