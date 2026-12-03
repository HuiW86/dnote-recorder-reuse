/// One topic of a summary's outline (features.md G1 大纲, also drawn as 思维导图), in the order
/// the recording took it up.
public struct OutlineItem: Codable, Equatable, Sendable {
    public var title: String
    public var points: [String]

    public init(title: String, points: [String]) {
        self.title = title
        self.points = points
    }
}
