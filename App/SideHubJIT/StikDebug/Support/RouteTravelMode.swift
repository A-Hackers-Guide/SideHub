import SwiftUI
import MapKit

// Moved out of StikDebug's MapSelectionView so the engine builds without its screens.
enum RouteTravelMode: String, Codable, CaseIterable {
    case driving, walking, running, cycling

    var title: LocalizedStringKey {
        switch self {
        case .driving: return "Driving"
        case .walking: return "Walking"
        case .running: return "Running"
        case .cycling: return "Cycling"
        }
    }

    var icon: String {
        switch self {
        case .driving: return "car.fill"
        case .walking: return "figure.walk"
        case .running: return "figure.run"
        case .cycling: return "bicycle"
        }
    }

    var transportType: MKDirectionsTransportType {
        switch self {
        case .driving: return .automobile
        case .walking, .running: return .walking
        case .cycling: return .cycling
        }
    }

    var fixedSpeed: CLLocationSpeed? {
        switch self {
        case .driving: return nil
        case .walking: return 3 * 0.44704
        case .running: return 6 * 0.44704
        case .cycling: return 13 * 0.44704
        }
    }
}
