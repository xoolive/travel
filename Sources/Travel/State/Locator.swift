import CoreLocation

/// Where the Mac is, once, from Location Services (Wi-Fi networks nearby):
/// the globe turns there at launch. Nothing when permission is refused or
/// no fix comes, and the globe keeps its default view.
@MainActor
final class Locator: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var completion: ((LatLon) -> Void)?

    /// Asks for permission the first time (a system dialog), then for one fix.
    func locate(_ completion: @escaping (LatLon) -> Void) {
        self.completion = completion
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyKilometer
        switch manager.authorizationStatus {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .authorized, .authorizedAlways: manager.requestLocation()
        default: self.completion = nil
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            guard self.completion != nil else { return }
            switch status {
            case .authorized, .authorizedAlways: self.manager.requestLocation()
            case .notDetermined: break
            default: self.completion = nil
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let last = locations.last else { return }
        let here = LatLon(latitude: last.coordinate.latitude, longitude: last.coordinate.longitude)
        Task { @MainActor in
            self.completion?(here)
            self.completion = nil
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in self.completion = nil }
    }
}
