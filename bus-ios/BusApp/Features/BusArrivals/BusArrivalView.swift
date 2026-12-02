import SwiftUI

struct BusArrivalView: View {
    @Environment(\.openURL) private var openURL

    let busStop: BusStop

    @State private var viewModel: BusArrivalViewModel
    @State private var reminderViewModel: ArrivalReminderViewModel
    private let timeFormatter: ArrivalTimeFormatter
    private let favoriteBusStopsViewModel: FavoriteBusStopsViewModel

    init(
        busStop: BusStop,
        apiClient: any BusArrivalAPIClient,
        favoriteBusStopsViewModel: FavoriteBusStopsViewModel,
        reminderScheduler: any ArrivalReminderScheduling = UserNotificationArrivalReminderScheduler(),
        timeFormatter: ArrivalTimeFormatter = ArrivalTimeFormatter()
    ) {
        self.busStop = busStop
        self.timeFormatter = timeFormatter
        self.favoriteBusStopsViewModel = favoriteBusStopsViewModel
        _viewModel = State(
            initialValue: BusArrivalViewModel(
                stopCode: busStop.stopCode,
                apiClient: apiClient
            )
        )
        _reminderViewModel = State(
            initialValue: ArrivalReminderViewModel(
                stopCode: busStop.stopCode,
                stopName: busStop.description,
                scheduler: reminderScheduler
            )
        )
    }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(busStop.description)
                        .font(.title2.bold())

                    Text(busStop.roadName)
                        .foregroundStyle(.secondary)

                    Label("Stop \(busStop.stopCode)", systemImage: "mappin.and.ellipse")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .combine)
            }

            arrivalsContent
        }
        .navigationTitle("Live Arrivals")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                FavoriteToggleButton(
                    busStop: busStop,
                    viewModel: favoriteBusStopsViewModel
                )
            }
        }
        .refreshable {
            await viewModel.load()
        }
        .task {
            await viewModel.runAutoRefresh()
        }
        .task {
            await reminderViewModel.loadPendingReminders()
        }
        .alert("Reminder Unavailable", isPresented: reminderErrorIsPresented) {
            if reminderViewModel.permissionDenied {
                Button("Open Settings") {
                    openURL(URL(string: UIApplication.openSettingsURLString)!)
                }
            }
            Button("OK", role: .cancel) {
                reminderViewModel.dismissError()
            }
        } message: {
            Text(reminderViewModel.errorMessage ?? "The reminder could not be created.")
        }
    }

    @ViewBuilder
    private var arrivalsContent: some View {
        switch viewModel.state {
        case .loading:
            Section {
                HStack {
                    Spacer()
                    ProgressView("Loading arrivals...")
                    Spacer()
                }
                .padding(.vertical, 32)
            }

        case .empty:
            Section {
                ContentUnavailableView {
                    Label("No Services", systemImage: "bus")
                } description: {
                    Text("No live bus services are available for this stop right now.")
                }
            }

        case let .failed(message):
            Section {
                ContentUnavailableView {
                    Label("Couldn’t Load Arrivals", systemImage: "wifi.exclamationmark")
                } description: {
                    Text(message)
                } actions: {
                    Button("Try Again") {
                        Task { await viewModel.load() }
                    }
                }
            }

        case .loaded:
            Section("Services") {
                ForEach(viewModel.services) { service in
                    BusServiceArrivalRow(
                        service: service,
                        timeFormatter: timeFormatter,
                        reminderViewModel: reminderViewModel
                    )
                }
            }
        }
    }

    private var reminderErrorIsPresented: Binding<Bool> {
        Binding(
            get: { reminderViewModel.errorMessage != nil },
            set: { isPresented in
                if !isPresented {
                    reminderViewModel.dismissError()
                }
            }
        )
    }
}

private struct BusServiceArrivalRow: View {
    let service: BusServiceArrival
    let timeFormatter: ArrivalTimeFormatter
    let reminderViewModel: ArrivalReminderViewModel

    @State private var showingReminderOptions = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text(service.serviceNo)
                        .font(.title2.bold().monospacedDigit())

                    Spacer()

                    Text(service.operator)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    reminderButton
                }

                BusPredictionDetails(
                    predictions: (0..<3).map { service.arrivals[safe: $0] },
                    now: context.date,
                    timeFormatter: timeFormatter
                )
            }
            .padding(.vertical, 6)
        }
        .confirmationDialog(
            "Bus \(service.serviceNo) Reminder",
            isPresented: $showingReminderOptions,
            titleVisibility: .visible
        ) {
            reminderActions
        } message: {
            Text("This reminder applies only to the next displayed bus and will not repeat.")
        }
    }

    @ViewBuilder
    private var reminderButton: some View {
        if reminderViewModel.schedulingServiceNo == service.serviceNo {
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel("Scheduling reminder")
        } else if reminderViewModel.activeReminder(for: service.serviceNo) != nil
                    || !reminderViewModel.availableLeadTimes(for: service).isEmpty {
            Button {
                showingReminderOptions = true
            } label: {
                Image(
                    systemName: reminderViewModel.activeReminder(for: service.serviceNo) == nil
                        ? "bell.badge"
                        : "bell.fill"
                )
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(
                reminderViewModel.activeReminder(for: service.serviceNo) == nil
                    ? "Set one-off reminder for bus \(service.serviceNo)"
                    : "Manage reminder for bus \(service.serviceNo)"
            )
        }
    }

    @ViewBuilder
    private var reminderActions: some View {
        if let reminder = reminderViewModel.activeReminder(for: service.serviceNo) {
            Button("Cancel \(reminder.leadTimeMinutes)-Minute Reminder", role: .destructive) {
                reminderViewModel.cancelReminder(for: service.serviceNo)
            }
        } else {
            ForEach(reminderViewModel.availableLeadTimes(for: service), id: \.self) { minutes in
                Button("Notify \(minutes) Minute\(minutes == 1 ? "" : "s") Before") {
                    Task {
                        await reminderViewModel.scheduleReminder(
                            for: service,
                            leadTimeMinutes: minutes
                        )
                    }
                }
            }
        }
    }
}

private struct BusPredictionDetails: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .caption2) private var iconWidth = 19.0

    let predictions: [BusArrivalPrediction?]
    let now: Date
    let timeFormatter: ArrivalTimeFormatter

    var body: some View {
        if dynamicTypeSize >= .xxLarge {
            stackedPredictions
        } else {
            alignedPredictions
                .accessibilityRepresentation { stackedPredictions }
        }
    }

    private var alignedPredictions: some View {
        VStack(spacing: 6) {
            predictionRow { time(for: $0) }
            predictionRow { detail(.load, for: $0) }

            if predictions.contains(where: { $0 != nil }) {
                predictionRow { detail(.busType, for: $0) }
                predictionRow { detail(.wheelchair, for: $0) }
            }
        }
        .background {
            HStack(spacing: 0) {
                Color.clear
                Divider()
                Color.clear
                Divider()
                Color.clear
            }
        }
    }

    private var stackedPredictions: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(predictions.indices, id: \.self) { index in
                let prediction = predictions[index]
                if index > predictions.startIndex { Divider() }

                VStack(alignment: .leading, spacing: 6) {
                    time(for: prediction)
                    detail(.load, for: prediction)
                    if prediction != nil {
                        detail(.busType, for: prediction)
                        detail(.wheelchair, for: prediction)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    // Keep all prediction columns the same width, including empty slots.
    private func predictionRow<Content: View>(
        @ViewBuilder content: @escaping (BusArrivalPrediction?) -> Content
    ) -> some View {
        HStack(alignment: .top, spacing: 16) {
            ForEach(predictions.indices, id: \.self) { index in
                content(predictions[index])
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func time(for prediction: BusArrivalPrediction?) -> some View {
        Text(timeFormatter.string(for: prediction?.estimatedArrival, relativeTo: now))
            .font(.headline.monospacedDigit())
            .foregroundStyle(prediction == nil ? .secondary : .primary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
    }

    private func detail(_ field: PredictionDetail, for prediction: BusArrivalPrediction?) -> some View {
        Group {
            if let prediction {
                switch field {
                case .load:
                    detailLabel(prediction.load.compactDisplayName, spokenLabel: prediction.load.displayName) {
                        Image(systemName: "person.2")
                            .foregroundStyle(prediction.load.indicatorColor(in: colorScheme))
                    }
                case .wheelchair:
                    wheelchairStatus(accessible: prediction.wheelchairAccessible)
                case .busType:
                    detailLabel(
                        prediction.type == .unknown ? "Unknown" : prediction.type.displayName,
                        spokenLabel: prediction.type.displayName
                    ) {
                        if prediction.type == .unknown {
                            Image(systemName: "questionmark")
                        } else {
                            BusProfileIcon(type: prediction.type)
                                .stroke(style: StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round))
                                .frame(width: iconWidth, height: iconWidth * 0.73)
                        }
                    }
                }
            } else if field == .load {
                Text("No prediction")
            } else {
                Color.clear.frame(height: 0).accessibilityHidden(true)
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }

    private func detailLabel<Icon: View>(
        _ title: String,
        spokenLabel: String? = nil,
        @ViewBuilder icon: () -> Icon
    ) -> some View {
        HStack(spacing: 4) {
            icon().frame(width: iconWidth)
            Text(title)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenLabel ?? title)
    }

    private func wheelchairStatus(accessible: Bool) -> some View {
        Image(systemName: accessible ? "figure.roll" : "xmark")
            .fontWeight(.semibold)
            .foregroundStyle(accessible ? Color.blue : Color.secondary)
            .frame(width: iconWidth)
            .accessibilityLabel(accessible ? "Wheelchair accessible" : "Not wheelchair accessible")
    }

    private enum PredictionDetail {
        case load, wheelchair, busType
    }
}

private extension BusLoad {
    func indicatorColor(in colorScheme: ColorScheme) -> Color {
        switch self {
        case .seatsAvailable:
            colorScheme == .dark ? .green : Color(red: 0.13, green: 0.49, blue: 0.25)
        case .standingAvailable:
            colorScheme == .dark ? .yellow : Color(red: 0.65, green: 0.45, blue: 0.02)
        case .limitedStanding:
            .red
        case .unknown:
            .secondary
        }
    }

    var compactDisplayName: String {
        switch self {
        case .seatsAvailable: "Seats"
        case .standingAvailable: "Standing"
        case .limitedStanding: "Limited"
        case .unknown: "Unknown"
        }
    }
}

private struct BusProfileIcon: Shape {
    let type: BusType

    func path(in rect: CGRect) -> Path {
        let isBendy = type == .bendy
        let left: CGFloat = isBendy ? 1 : 3
        let right: CGFloat = isBendy ? 21 : 19
        let top: CGFloat = type == .doubleDeck ? 1 : 5
        var profile = Path(
            roundedRect: CGRect(x: left, y: top, width: right - left, height: 12 - top),
            cornerRadius: 1.5
        )

        // Draw a window band on each deck and a joint across the articulated body.
        for y: CGFloat in type == .doubleDeck ? [4, 8] : [8] {
            if isBendy {
                profile.move(to: CGPoint(x: left, y: y))
                profile.addLine(to: CGPoint(x: 9, y: y))
                profile.move(to: CGPoint(x: 12, y: y))
            } else {
                profile.move(to: CGPoint(x: left, y: y))
            }
            profile.addLine(to: CGPoint(x: right, y: y))
        }
        if isBendy {
            for x: CGFloat in [9, 12] {
                profile.move(to: CGPoint(x: x, y: top))
                profile.addLine(to: CGPoint(x: x, y: 12))
            }
        }

        for x: CGFloat in isBendy ? [4, 7, 17] : [6, 16] {
            profile.addEllipse(in: CGRect(x: x - 1, y: 12, width: 2, height: 2))
        }

        return profile.applying(CGAffineTransform(scaleX: rect.width / 22, y: rect.height / 16))
    }
}

private extension Collection {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

#Preview {
    NavigationStack {
        BusArrivalView(
            busStop: BusStop(
                stopCode: "01012",
                roadName: "Victoria St",
                description: "Hotel Grand Pacific",
                latitude: 1.29685,
                longitude: 103.853
            ),
            apiClient: PreviewBusArrivalAPIClient(),
            favoriteBusStopsViewModel: .preview()
        )
    }
}

private struct PreviewBusArrivalAPIClient: BusArrivalAPIClient {
    func arrivals(for stopCode: String) async throws -> BusArrivalResponse {
        BusArrivalResponse(
            stopCode: stopCode,
            services: [
                BusServiceArrival(
                    serviceNo: "15",
                    operator: "GAS",
                    arrivals: [
                        prediction(minutes: 3, load: .seatsAvailable, accessible: true, type: .singleDeck),
                        prediction(minutes: 6, load: .standingAvailable, accessible: false, type: .doubleDeck),
                        prediction(minutes: 9, load: .limitedStanding, accessible: true, type: .bendy)
                    ]
                ),
                BusServiceArrival(
                    serviceNo: "107M",
                    operator: "SBST",
                    arrivals: [prediction(minutes: 5, load: .unknown, accessible: true, type: .unknown)]
                )
            ]
        )
    }

    private func prediction(minutes: Double, load: BusLoad, accessible: Bool, type: BusType) -> BusArrivalPrediction {
        BusArrivalPrediction(
            originCode: "77009",
            destinationCode: "77009",
            estimatedArrival: Date().addingTimeInterval(minutes * 60),
            monitored: true,
            latitude: nil,
            longitude: nil,
            visitNumber: nil,
            load: load,
            wheelchairAccessible: accessible,
            type: type
        )
    }
}
