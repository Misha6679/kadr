import CoreGraphics
import Foundation

struct PlacePrint: Codable, Equatable { var data: Data }
enum Places {
    static func describe(_ image: CGImage) -> PlacePrint? { nil }
    static func common(_ a: PlacePrint, _ b: PlacePrint) -> Int { 0 }
    static func same(_ a: PlacePrint, _ b: PlacePrint) -> Bool { false }
    static func groups(_ prints: [PlacePrint?], tied: [Int]) -> [Int] { tied }
}

enum CutFinder {
    static func read(_ url: URL, progress: (Double) async -> Void) async throws -> (cuts: [Double], length: Double) { ([], 0) }
}
