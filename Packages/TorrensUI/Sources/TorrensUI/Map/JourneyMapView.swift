import MapKit
import SwiftUI
import TorrensCore

/// A journey drawn on the map: the line of each ride between its stops, the
/// walks, the stops, the vehicles running the rides and the user's position.
struct JourneyMapView: View {
    @State private var model: JourneyMapModel
    @Environment(\.scenePhase) private var scenePhase
    private let session: TimetableSession

    /// `RootView` creates the map with exactly these arguments. The map reads
    /// the session's timetable once: it keeps what it loaded if a newer
    /// timetable is installed while it is on screen.
    init(journey: Journey, session: TimetableSession, live: (any LiveQuerying)?, now: @escaping @Sendable () -> Date) {
        self.session = session
        _model = State(
            initialValue: JourneyMapModel(journey: journey, timetable: session.timetable, live: live, now: now, location: SystemLocationAuthority()))
    }

    var body: some View {
        Group {
            if model.isLoaded {
                // Created once the journey is known, so the camera starts on it.
                JourneyMap(model: model)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("Map")
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.load() }
        // Vehicles are asked for only while the map is on screen and the app
        // is active: the task is cancelled when either stops being true.
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            await model.pollVehicles()
        }
        .onAppear { model.userLocation.start() }
        .catchingUp(session, when: model.needsNewTimetable)
    }
}

/// The symbols only the map draws. `SymbolTests` has the app's other symbols;
/// `MapSymbolTests` confirms these exist.
enum MapSymbol: String, CaseIterable {
    /// The locate button while the map follows the user.
    case following = "location.fill"
    /// Back to the whole journey.
    case wholeJourney = "point.topleft.down.to.point.bottomright.curvepath"
}

extension Coordinate {
    fileprivate var location: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

extension MapRegion {
    fileprivate var coordinateRegion: MKCoordinateRegion {
        MKCoordinateRegion(center: center.location, span: MKCoordinateSpan(latitudeDelta: latitudeSpan, longitudeDelta: longitudeSpan))
    }
}

private struct JourneyMap: View {
    let model: JourneyMapModel
    @State private var position: MapCameraPosition
    /// Which way is up on the map, in degrees clockwise from north.
    @State private var heading = 0.0
    /// Whether the map is zoomed in far enough to name the passing stops.
    @State private var showsStopNames = false
    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var mapScope

    init(model: JourneyMapModel) {
        self.model = model
        _position = State(initialValue: .region((model.region ?? .fallback).coordinateRegion))
    }

    private var journeyRegion: MKCoordinateRegion { (model.region ?? .fallback).coordinateRegion }
    private var isDark: Bool { colorScheme == .dark }

    var body: some View {
        Map(position: $position, scope: mapScope) {
            // Under everything else: the way a vehicle has still to come.
            ForEach(model.approaches) { approach in
                MapPolyline(coordinates: approach.points.map(\.location))
                    .stroke(Color(approachPalette.casing), style: StrokeStyle(lineWidth: 9, lineCap: .round, lineJoin: .round))
            }
            ForEach(model.approaches) { approach in
                MapPolyline(coordinates: approach.points.map(\.location))
                    .stroke(Color(approachPalette.line), style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
            }
            // Edges first, so no line is cut by the edge of the next one.
            ForEach(rides) { ride in
                MapPolyline(coordinates: ride.line.points.map(\.location))
                    .stroke(Color(ride.palette.casing), style: StrokeStyle(lineWidth: 9, lineCap: .round, lineJoin: .round))
            }
            ForEach(rides) { ride in
                MapPolyline(coordinates: ride.line.points.map(\.location))
                    .stroke(Color(ride.palette.line), style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
            }
            ForEach(walks) { walk in
                MapPolyline(coordinates: walk.points.map(\.location))
                    .stroke(Color(RouteColors.mapWalk(onDarkMap: isDark)), style: StrokeStyle(lineWidth: 4, lineCap: .round, dash: [0.1, 8]))
            }
            // Under the journey's own stops, which are larger and always
            // named. These get their names once the map is zoomed in.
            ForEach(model.approachStops) { stop in
                Annotation(stop.name, coordinate: stop.coordinate.location, anchor: .center) {
                    PassingDot(isOnApproach: true)
                        .accessibilityHidden(true)
                }
                .annotationTitles(showsStopNames ? .automatic : .hidden)
            }
            ForEach(model.passingStops) { stop in
                Annotation(stop.name, coordinate: stop.coordinate.location, anchor: .center) {
                    PassingDot()
                        // The service's screen lists them; here they would be
                        // dozens of unnamed points for VoiceOver.
                        .accessibilityHidden(true)
                }
                .annotationTitles(showsStopNames ? .automatic : .hidden)
            }
            ForEach(Array(model.stops.enumerated()), id: \.element.id) { index, stop in
                Annotation(stop.name, coordinate: stop.coordinate.location, anchor: .center) {
                    StopDot(role: stop.role)
                        .accessibilityElement()
                        .accessibilityLabel(stop.spokenLabel)
                        .accessibilityIdentifier("map.stop.\(index)")
                }
            }
            ForEach(Array(model.vehicles.enumerated()), id: \.element.id) { index, vehicle in
                Annotation(vehicle.spokenLabel, coordinate: vehicle.coordinate.location, anchor: .center) {
                    VehicleMarker(vehicle: vehicle, mapHeading: heading)
                        .accessibilityElement()
                        .accessibilityLabel(vehicle.spokenLabel)
                        .accessibilityValue(vehicle.spokenValue)
                        .accessibilityIdentifier("map.vehicle.\(index)")
                }
                .annotationTitles(.hidden)
            }
            if model.userLocation.isShown {
                UserAnnotation()
            }
        }
        .mapStyle(.standard(elevation: .flat, pointsOfInterest: .including([.publicTransport]), showsTraffic: false))
        .mapControls {
            MapScaleView()
        }
        .onMapCameraChange(frequency: .continuous) { context in
            // Vehicle arrows point along the ground, so they turn with the map.
            if abs(context.camera.heading - heading) > 0.5 {
                heading = context.camera.heading
            }
            let isNear = JourneyMapModel.showsStopNames(latitudeSpan: context.region.span.latitudeDelta)
            if isNear != showsStopNames {
                showsStopNames = isNear
            }
        }
        .accessibilityIdentifier("map.view")
        .safeAreaInset(edge: .bottom, spacing: 0) { notes }
        .overlay(alignment: .topTrailing) { controls }
        .mapScope(mapScope)
    }

    private struct Ride: Identifiable {
        var line: MapLine
        var palette: MapLinePalette
        var id: Int { line.id }
    }

    private var rides: [Ride] {
        model.lines.compactMap { line in
            guard case .ride(let route) = line.kind else { return nil }
            return Ride(line: line, palette: RouteColors.mapLine(colorHex: route.colorHex, onDarkMap: isDark))
        }
    }

    private var approachPalette: MapLinePalette { RouteColors.mapApproach(onDarkMap: isDark) }

    private var walks: [MapLine] {
        model.lines.filter { $0.kind == .walk }
    }

    @ViewBuilder private var notes: some View {
        if !model.notes.isEmpty {
            VStack(spacing: 6) {
                ForEach(model.notes, id: \.self) { note in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(note == .timetableOutdated ? Symbol.update : Symbol.note)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text(note.text)
                    }
                    .font(.footnote)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("map.note")
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
        }
    }

    private var controls: some View {
        VStack(spacing: 10) {
            if model.userLocation.isShown {
                MapButton(symbol: position.followsUserLocation ? MapSymbol.following.rawValue : Symbol.locate.rawValue, label: "Show my location") {
                    withAnimation { position = .userLocation(fallback: .region(journeyRegion)) }
                }
                .accessibilityIdentifier("map.locate")
            }
            MapButton(symbol: MapSymbol.wholeJourney.rawValue, label: "Show whole journey") {
                withAnimation { position = .region(journeyRegion) }
            }
            .accessibilityIdentifier("map.fit")
            MapCompass(scope: mapScope)
        }
        .padding(12)
    }
}

/// A round button over the map.
private struct MapButton: View {
    let symbol: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.body.weight(.medium))
                .frame(width: 44, height: 44)
                .background(.regularMaterial, in: Circle())
                .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
        }
        .accessibilityLabel(label)
    }
}

/// A stop: a ring that shows on light and dark tiles alike. The journey's
/// last stop is filled in.
private struct StopDot: View {
    let role: MapStop.Role

    var body: some View {
        let isEnd = role == .end
        Circle()
            .fill(isEnd ? Color.black : Color.white)
            .overlay(Circle().strokeBorder(isEnd ? Color.white : Color.black, lineWidth: 3))
            .frame(width: 16, height: 16)
            // The thin outer edge keeps the ring off tiles of its own colour.
            .padding(1)
            .background(isEnd ? Color.black : Color.white, in: Circle())
            .shadow(color: .black.opacity(0.3), radius: 1.5)
    }
}

/// A stop the ride passes: a small white dot on the line. On the grey line
/// of a vehicle still on its way, the ring is grey too.
private struct PassingDot: View {
    var isOnApproach = false

    var body: some View {
        Circle()
            .fill(Color.white)
            .overlay(Circle().strokeBorder(isOnApproach ? Color(white: 0.4) : Color.black.opacity(0.75), lineWidth: 1.5))
            .frame(width: 9, height: 9)
    }
}

/// A vehicle: its mode on the route's colour, with an arrow on the rim for
/// the way it is heading when the feed says.
private struct VehicleMarker: View {
    let vehicle: MapVehicle
    /// Which way is up on the map, in degrees clockwise from north.
    let mapHeading: Double

    var body: some View {
        let palette = RouteColors.palette(colorHex: vehicle.route.colorHex, textColorHex: vehicle.route.textColorHex)
        let fill = palette.map { Color($0.background) } ?? Color(red: 0.2, green: 0.2, blue: 0.22)
        ZStack {
            if let bearing = vehicle.bearing {
                Arrowhead()
                    .fill(fill)
                    .stroke(Color.white, style: StrokeStyle(lineWidth: 2, lineJoin: .round))
                    .frame(width: 16, height: 12)
                    .offset(y: -20)
                    .rotationEffect(.degrees(bearing - mapHeading))
            }
            Circle()
                .fill(fill)
                .overlay(Circle().strokeBorder(Color.white, lineWidth: 2))
                .frame(width: 30, height: 30)
                .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
            Image(vehicle.route.mode.symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.map { Color($0.text) } ?? Color.white)
        }
        .frame(width: 56, height: 56)
    }
}

/// A triangle pointing up.
private struct Arrowhead: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.midX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}
