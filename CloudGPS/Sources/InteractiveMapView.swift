import SwiftUI
import MapKit

final class SGMapAnnotation: NSObject, MKAnnotation {
    enum Kind {
        case target
        case device
        case favorite
    }

    let coordinate: CLLocationCoordinate2D
    let title: String?
    let kind: Kind

    init(coordinate: CLLocationCoordinate2D, title: String, kind: Kind) {
        self.coordinate = coordinate
        self.title = title
        self.kind = kind
    }
}

struct InteractiveMapView: UIViewRepresentable {
    @Binding var region: MKCoordinateRegion
    let isSatellite: Bool
    let target: CLLocationCoordinate2D?
    let targetTitle: String
    let device: CLLocationCoordinate2D?
    let deviceSimulating: Bool
    let favorites: [CloudPlace]
    let onPick: (CLLocationCoordinate2D) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView(frame: .zero)
        map.delegate = context.coordinator
        map.mapType = isSatellite ? .satellite : .standard
        map.showsCompass = false
        map.showsScale = false
        map.showsUserLocation = false
        map.isRotateEnabled = false
        map.isPitchEnabled = false
        map.setRegion(region, animated: false)

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.numberOfTapsRequired = 1
        tap.delegate = context.coordinator
        map.addGestureRecognizer(tap)

        let longPress = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleLongPress(_:)))
        longPress.minimumPressDuration = 0.45
        longPress.delegate = context.coordinator
        map.addGestureRecognizer(longPress)

        context.coordinator.mapView = map
        context.coordinator.syncAnnotations()
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        context.coordinator.parent = self
        let desiredType: MKMapType = isSatellite ? .satellite : .standard
        if map.mapType != desiredType {
            map.mapType = desiredType
        }

        let current = map.region
        let centerMoved = abs(current.center.latitude - region.center.latitude) > 0.00008 ||
            abs(current.center.longitude - region.center.longitude) > 0.00008
        let spanChanged = abs(current.span.latitudeDelta - region.span.latitudeDelta) >
            max(region.span.latitudeDelta * 0.015, 0.00005) ||
            abs(current.span.longitudeDelta - region.span.longitudeDelta) >
            max(region.span.longitudeDelta * 0.015, 0.00005)
        if centerMoved || spanChanged {
            context.coordinator.suppressRegionBinding = true
            map.setRegion(region, animated: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak coord = context.coordinator] in
                coord?.suppressRegionBinding = false
            }
        }
        context.coordinator.syncAnnotations()
    }

    final class Coordinator: NSObject, MKMapViewDelegate, UIGestureRecognizerDelegate {
        var parent: InteractiveMapView
        weak var mapView: MKMapView?
        private var annotationSignature: String = ""
        var suppressRegionBinding: Bool = false

        init(_ parent: InteractiveMapView) {
            self.parent = parent
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended, let map = mapView else { return }
            let point = gesture.location(in: map)
            let coordinate = map.convert(point, toCoordinateFrom: map)
            guard CLLocationCoordinate2DIsValid(coordinate),
                  coordinate.latitude >= -90, coordinate.latitude <= 90,
                  coordinate.longitude >= -180, coordinate.longitude <= 180 else { return }
            parent.onPick(coordinate)
        }

        @objc func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
            guard gesture.state == .began, let map = mapView else { return }
            let point = gesture.location(in: map)
            let coordinate = map.convert(point, toCoordinateFrom: map)
            guard CLLocationCoordinate2DIsValid(coordinate) else { return }
            parent.onPick(coordinate)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            if suppressRegionBinding {
                suppressRegionBinding = false
                return
            }
            let current = mapView.region
            let binding = parent.region
            let centerMoved = abs(current.center.latitude - binding.center.latitude) > 0.00008 ||
                abs(current.center.longitude - binding.center.longitude) > 0.00008
            let spanChanged = abs(current.span.latitudeDelta - binding.span.latitudeDelta) >
                max(binding.span.latitudeDelta * 0.015, 0.00005) ||
                abs(current.span.longitudeDelta - binding.span.longitudeDelta) >
                max(binding.span.longitudeDelta * 0.015, 0.00005)
            guard centerMoved || spanChanged else { return }
            DispatchQueue.main.async { [weak self] in
                self?.parent.region = current
            }
        }

        func syncAnnotations() {
            guard let map = mapView else { return }
            var signatureParts: [String] = []
            if let t = parent.target {
                signatureParts.append("T|\(t.latitude)|\(t.longitude)|\(parent.targetTitle)")
            }
            if let d = parent.device {
                signatureParts.append("D|\(d.latitude)|\(d.longitude)|\(parent.deviceSimulating)")
            }
            for f in parent.favorites {
                signatureParts.append("F|\(f.id)|\(f.lat)|\(f.lon)|\(f.name)")
            }
            let signature = signatureParts.joined(separator: ";")
            guard signature != annotationSignature else { return }
            annotationSignature = signature

            let existing = map.annotations.filter { !($0 is MKUserLocation) }
            map.removeAnnotations(existing)

            if let t = parent.target {
                let title = parent.targetTitle.isEmpty ? "目标位置" : parent.targetTitle
                map.addAnnotation(SGMapAnnotation(coordinate: t, title: title, kind: .target))
            }
            if let d = parent.device {
                var overlapsTarget = false
                if let t = parent.target {
                    overlapsTarget = abs(t.latitude - d.latitude) < 0.00015 &&
                        abs(t.longitude - d.longitude) < 0.00015
                }
                if !overlapsTarget {
                    map.addAnnotation(SGMapAnnotation(
                        coordinate: d,
                        title: parent.deviceSimulating ? "当前模拟位置" : "当前真实位置",
                        kind: .device
                    ))
                }
            }
            for f in parent.favorites {
                let coord = CLLocationCoordinate2D(latitude: f.lat, longitude: f.lon)
                if let t = parent.target,
                   abs(t.latitude - f.lat) < 0.0001, abs(t.longitude - f.lon) < 0.0001 {
                    continue
                }
                map.addAnnotation(SGMapAnnotation(coordinate: coord, title: f.name, kind: .favorite))
            }
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard let sg = annotation as? SGMapAnnotation else { return nil }
            let identifier = "sg-pin"
            let view = (mapView.dequeueReusableAnnotationView(withIdentifier: identifier) as? MKMarkerAnnotationView)
                ?? MKMarkerAnnotationView(annotation: sg, reuseIdentifier: identifier)
            view.annotation = sg
            view.canShowCallout = true
            view.animatesWhenAdded = false
            switch sg.kind {
            case .target:
                view.markerTintColor = UIColor.systemRed
                view.glyphImage = UIImage(systemName: "mappin")
                view.displayPriority = .required
            case .device:
                view.markerTintColor = UIColor.systemTeal
                view.glyphImage = UIImage(systemName: "location.fill")
                view.displayPriority = .defaultHigh
            case .favorite:
                view.markerTintColor = UIColor.systemOrange
                view.glyphImage = UIImage(systemName: "star.fill")
                view.displayPriority = .defaultLow
            }
            return view
        }
    }
}