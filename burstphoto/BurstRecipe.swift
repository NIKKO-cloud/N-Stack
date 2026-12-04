import Foundation

enum MergeAlgorithm: String, Encodable, Hashable {
    case fast = "Fast"
    case hq = "Higher quality"
    case motionHQ = "Motion-safe HQ"
    case clean = "Clean background"

    var supportsStaticDetail: Bool { self == .hq || self == .motionHQ }

    func recovery(_ override: BackgroundRecovery) -> BackgroundRecovery {
        switch self {
        case .clean: return .guided
        case .motionHQ: return .motion
        default: return override
        }
    }
}

enum AlignmentSize: String, Encodable {
    case small = "Small", medium = "Medium", large = "Large"

    var tile: Int {
        switch self {
        case .small: return 16
        case .medium: return 32
        case .large: return 64
        }
    }

    var search: Int {
        switch self {
        case .small: return 128
        case .medium: return 64
        case .large: return 32
        }
    }
}

enum ExposureControl: String, Encodable {
    case off = "Off"
    case fullRange = "LinearFullRange"
    case linearPlusOne = "Linear1EV"
    case curve = "Curve0EV"
    case curvePlusOne = "Curve1EV"
}

enum OutputBitDepth: String, Encodable {
    case native = "Native", sixteenBit = "16Bit"
}

struct MergeRecipe: Encodable, Equatable {
    var algorithm: MergeAlgorithm
    var staticDetail = false
    var tile: AlignmentSize = .medium
    var search: AlignmentSize = .medium
    var exposure: ExposureControl = .fullRange
    var bitDepth: OutputBitDepth = .native
    var postMergeGain = true
}

// Geometry uses the calibration actually applied to the inputs. The output
// exposure curve and bit depth are applied after fusion and have no entry here.
struct BurstGeometry: Equatable {
    let tile: AlignmentSize
    let search: AlignmentSize
    let uncalibrated: Bool
}

enum FusionMethod: Equatable {
    case average, spatial, frequency
}

struct FusionKey: Equatable {
    let geometry: BurstGeometry
    let reference: Int
    let level: Int
    let method: FusionMethod
    var recovery: BackgroundRecovery
    let staticDetail: Bool
    let postMergeGain: Bool
}

struct BurstOutputKey: Equatable {
    let recipe: MergeRecipe
    let level: Int
    let reference: Int?
}

enum ComparisonSide: String {
    case a = "A", b = "B"
}
