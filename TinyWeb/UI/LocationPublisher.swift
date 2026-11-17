import CoreLocation
import Foundation

/// Publishes this phone's location while sharing is on, using
/// the OS significant-change service only: the system wakes the
/// app on real movement, so there is no continuous GPS and
/// almost no battery cost. Each update is handed to `onLocation`
/// (the app model signs and submits it). When the person has
/// denied location permission, sharing is effectively off and
/// `isDenied` says so for the settings note.
@MainActor
public final class LocationPublisher: NSObject, ObservableObject {
    @Published public private(set) var authorizationStatus: CLAuthorizationStatus
    @Published public private(set) var isPublishing: Bool = false

    private let manager = CLLocationManager()
    private var mode: LocationSharingMode = .off
    /// (latitude, longitude, accuracy in meters)
    private var onLocation: ((Double, Double, Double) -> Void)?

    public override init() {
        authorizationStatus = CLLocationManager().authorizationStatus
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    /// True when permission is denied or restricted: sharing
    /// shows as off, with a note, and nothing is published.
    public var isDenied: Bool {
        authorizationStatus == .denied || authorizationStatus == .restricted
    }

    /// Sharing is live only when the chosen mode is on and the
    /// system has granted the matching permission.
    public var isEffectivelySharing: Bool {
        mode.isOn && !isDenied && isPublishing
    }

    /// Points the publisher at the current choice and starts or
    /// stops significant-change updates to match.
    public func apply(
        mode: LocationSharingMode,
        onLocation: ((Double, Double, Double) -> Void)? = nil
    ) {
        self.mode = mode
        if let onLocation { self.onLocation = onLocation }
        guard mode.isOn else {
            stop()
            return
        }
        requestAuthorization(for: mode)
        start()
    }

    /// Asks for the authorization matching the chosen mode:
    /// "Always" needs always authorization; "While using the
    /// app" needs when-in-use.
    public func requestAuthorization(for mode: LocationSharingMode) {
        switch mode {
        case .off:
            break
        case .whenInUse:
            if authorizationStatus == .notDetermined {
                manager.requestWhenInUseAuthorization()
            }
        case .always:
            switch authorizationStatus {
            case .notDetermined:
                manager.requestWhenInUseAuthorization()
            case .authorizedWhenInUse:
                manager.requestAlwaysAuthorization()
            default:
                break
            }
        }
    }

    public func start() {
        guard mode.isOn, !isDenied else {
            isPublishing = false
            return
        }
        guard CLLocationManager.significantLocationChangeMonitoringAvailable() else {
            isPublishing = false
            return
        }
        manager.startMonitoringSignificantLocationChanges()
        isPublishing = true
    }

    public func stop() {
        manager.stopMonitoringSignificantLocationChanges()
        isPublishing = false
    }
}

extension LocationPublisher: CLLocationManagerDelegate {
    public nonisolated func locationManager(
        _ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]
    ) {
        guard let fix = locations.last else { return }
        let latitude = fix.coordinate.latitude
        let longitude = fix.coordinate.longitude
        let accuracy = max(fix.horizontalAccuracy, 0)
        Task { @MainActor [weak self] in
            guard let self, self.mode.isOn, !self.isDenied else { return }
            self.onLocation?(latitude, longitude, accuracy)
        }
    }

    public nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.authorizationStatus = status
            if self.isDenied {
                self.stop()
            } else if self.mode.isOn {
                // "Always" chosen from the when-in-use prompt:
                // step up now that when-in-use is granted.
                if self.mode == .always, status == .authorizedWhenInUse {
                    self.manager.requestAlwaysAuthorization()
                }
                self.start()
            }
        }
    }

    public nonisolated func locationManager(
        _ manager: CLLocationManager, didFailWithError error: Error
    ) {
        // A failed fix publishes nothing; the next significant
        // change retries. Denial is handled via authorization.
    }
}
