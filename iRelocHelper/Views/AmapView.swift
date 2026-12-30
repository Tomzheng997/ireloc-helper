import SwiftUI
import MapKit
import CoreLocation

/// 高德地图（瓦片底图）。高德瓦片是 GCJ-02 坐标系，
/// 标记点先把 WGS-84 转 GCJ-02 再画，不然偏几百米。
struct AmapView: UIViewRepresentable {
    var current: CLLocationCoordinate2D?
    var target: CLLocationCoordinate2D?

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.showsCompass = false
        map.showsScale = false
        let overlay = MKTileOverlay(
            urlTemplate: "https://webrd0{s}.is.autonavi.com/appmaptile?lang=zh_cn&size=1&scale=1&style=8&x={x}&y={y}&z={z}"
        )
        overlay.canReplaceMapContent = true
        map.addOverlay(overlay, level: .aboveLabels)
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        map.removeAnnotations(map.annotations)
        var points: [CLLocationCoordinate2D] = []
        if let current {
            let gcj = Self.gcj(current)
            points.append(gcj)
            let pin = MKPointAnnotation()
            pin.coordinate = gcj
            pin.title = "当前位置"
            map.addAnnotation(pin)
        }
        if let target {
            let gcj = Self.gcj(target)
            points.append(gcj)
            let pin = MKPointAnnotation()
            pin.coordinate = gcj
            pin.title = "目标"
            map.addAnnotation(pin)
        }
        let center = points.first
            ?? CLLocationCoordinate2D(latitude: 31.4000, longitude: 121.3800)
        let region = MKCoordinateRegion(
            center: center,
            span: MKCoordinateSpan(latitudeDelta: 0.02, longitudeDelta: 0.02)
        )
        if !context.coordinator.centered {
            map.setRegion(region, animated: false)
            context.coordinator.centered = true
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var centered = false

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            MKTileOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            let id = "pin"
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: id)
                as? MKMarkerAnnotationView
                ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: id)
            view.annotation = annotation
            view.markerTintColor = annotation.title == "目标" ? .systemGreen : .systemBlue
            view.canShowCallout = true
            return view
        }
    }

    private static func gcj(_ c: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        let g = CoordinateConverter.wgs84ToGcj02(latitude: c.latitude, longitude: c.longitude)
        return CLLocationCoordinate2D(latitude: g.latitude, longitude: g.longitude)
    }
}
