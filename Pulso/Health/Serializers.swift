import Foundation
import HealthKit
import CoreLocation

struct SerializerContext: Sendable {
    /// Read at serialize time so long-running backfills track timezone changes.
    let defaultTimeZone: @Sendable () -> TimeZone
    let formatter: TimestampFormatter

    static let live = SerializerContext(defaultTimeZone: { .current }, formatter: TimestampFormatter())
}

enum Serializers {
    /// Fields shared by every sample type. Timestamps keep the sample's own
    /// timezone when it recorded one (HKMetadataKeyTimeZone); otherwise the
    /// device timezone is used and `metadata.timeZone` stays absent so
    /// consumers can tell a recorded timezone from an assumed one.
    static func base(_ sample: HKSample, type: String, context: SerializerContext) -> SampleDTO {
        let recordedZone = (sample.metadata?[HKMetadataKeyTimeZone] as? String).flatMap {
            TimeZone(identifier: $0) ?? TimeZone(abbreviation: $0)
        }
        let zone = recordedZone ?? context.defaultTimeZone()
        return SampleDTO(
            uuid: sample.uuid.uuidString,
            type: type,
            start: context.formatter.string(sample.startDate, in: zone),
            end: context.formatter.string(sample.endDate, in: zone),
            source: sample.sourceRevision.source.name,
            sourceBundleId: sample.sourceRevision.source.bundleIdentifier,
            metadata: recordedZone.map { ["timeZone": .string($0.identifier)] }
        )
    }

    /// `scale` multiplies the converted value before it goes on the wire.
    /// Used for HealthKit's percent types, which read as fractions (0–1)
    /// via HKUnit.percent(): scale 100 delivers human-scale 0–100 under a
    /// "%" unit label.
    static func quantity(
        type: String, unit: HKUnit, unitLabel: String, scale: Double = 1
    ) -> @Sendable (HKSample, SerializerContext) -> SampleDTO? {
        { sample, context in
            guard let quantitySample = sample as? HKQuantitySample else { return nil }
            var dto = base(quantitySample, type: type, context: context)
            dto.value = .number(quantitySample.quantity.doubleValue(for: unit) * scale)
            dto.unit = unitLabel
            return dto
        }
    }

    /// Generic category-sample serializer. `valueName` maps the raw category
    /// value to its wire name; returning nil omits `value` entirely (for
    /// types like mindfulSession whose value is notApplicable — the interval
    /// itself is the data).
    static func category(
        type: String, valueName: @escaping @Sendable (Int) -> String?
    ) -> @Sendable (HKSample, SerializerContext) -> SampleDTO? {
        { sample, context in
            guard let categorySample = sample as? HKCategorySample else { return nil }
            var dto = base(categorySample, type: type, context: context)
            dto.value = valueName(categorySample.value).map(SampleValue.string)
            return dto
        }
    }

    /// Value is notApplicable (the event itself is the data); the one
    /// meaningful HealthKit metadata field becomes metadata.protectionUsed.
    @Sendable
    static func sexualActivity(_ sample: HKSample, context: SerializerContext) -> SampleDTO? {
        guard let categorySample = sample as? HKCategorySample else { return nil }
        var dto = base(categorySample, type: "sexualActivity", context: context)
        if let protectionUsed = categorySample.metadata?[HKMetadataKeySexualActivityProtectionUsed] as? Bool {
            var metadata = dto.metadata ?? [:]
            metadata["protectionUsed"] = .bool(protectionUsed)
            dto.metadata = metadata
        }
        return dto
    }

    static func standHourName(_ rawValue: Int) -> String {
        switch HKCategoryValueAppleStandHour(rawValue: rawValue) {
        case .stood: "stood"
        case .idle: "idle"
        default: "value_\(rawValue)"
        }
    }

    @Sendable
    static func sleep(_ sample: HKSample, context: SerializerContext) -> SampleDTO? {
        guard let categorySample = sample as? HKCategorySample else { return nil }
        var dto = base(categorySample, type: "sleepAnalysis", context: context)
        dto.value = .string(sleepStageName(categorySample.value))
        return dto
    }

    static func sleepStageName(_ rawValue: Int) -> String {
        switch HKCategoryValueSleepAnalysis(rawValue: rawValue) {
        case .inBed: "inBed"
        case .asleepUnspecified: "asleepUnspecified"
        case .awake: "awake"
        case .asleepCore: "asleepCore"
        case .asleepDeep: "asleepDeep"
        case .asleepREM: "asleepREM"
        default: "value_\(rawValue)"
        }
    }

    @Sendable
    static func workout(_ sample: HKSample, context: SerializerContext) -> SampleDTO? {
        guard let workout = sample as? HKWorkout else { return nil }
        var dto = base(workout, type: "workout", context: context)
        dto.workoutActivityType = WorkoutActivityName.name(for: workout.workoutActivityType)
        dto.duration = workout.duration
        // Statistics first; legacy totals (pre-iOS-16 recordings) as fallback.
        // HealthKit synthesizes zero-valued statistics for legacy-total
        // workouts, so zero sums count as absent — otherwise they shadow the
        // real legacy value.
        dto.totalEnergyBurned = positiveSum(workout, .activeEnergyBurned, unit: .kilocalorie())
            ?? workout.totalEnergyBurned?.doubleValue(for: .kilocalorie())
        dto.totalBasalEnergyBurned = positiveSum(workout, .basalEnergyBurned, unit: .kilocalorie())
        dto.totalDistance = distanceMeters(of: workout)

        let bpm = HKUnit.count().unitDivided(by: .minute())
        if let heartRate = workout.statistics(for: HKQuantityType(.heartRate)) {
            dto.averageHeartRate = heartRate.averageQuantity()?.doubleValue(for: bpm)
            dto.minimumHeartRate = heartRate.minimumQuantity()?.doubleValue(for: bpm)
            dto.maximumHeartRate = heartRate.maximumQuantity()?.doubleValue(for: bpm)
        }

        // Workouts carry their full metadata (routine names from third-party
        // apps, indoor flag, weather, …). HKTimeZone is folded into the
        // protocol's "timeZone" key by base() rather than passed through raw.
        var metadata = dto.metadata ?? [:]
        for (key, value) in workout.metadata ?? [:] where key != HKMetadataKeyTimeZone {
            metadata[key] = jsonValue(value, context: context)
        }
        dto.metadata = metadata.isEmpty ? nil : metadata
        return dto
    }

    /// Strings, numbers, and booleans pass through natively; HKQuantity,
    /// dates, and anything else are stringified.
    static func jsonValue(_ value: Any, context: SerializerContext) -> JSONValue {
        switch value {
        case let string as String:
            return .string(string)
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .bool(number.boolValue)
            }
            return .number(number.doubleValue)
        case let date as Date:
            return .string(context.formatter.string(date, in: context.defaultTimeZone()))
        default:
            return .string(String(describing: value))
        }
    }

    private static let distanceTypes: [HKQuantityTypeIdentifier] = [
        .distanceWalkingRunning, .distanceCycling, .distanceSwimming,
        .distanceWheelchair, .distanceDownhillSnowSports,
    ]

    private static func distanceMeters(of workout: HKWorkout) -> Double? {
        for identifier in distanceTypes {
            if let meters = positiveSum(workout, identifier, unit: .meter()) {
                return meters
            }
        }
        return workout.totalDistance?.doubleValue(for: .meter())
    }

    private static func positiveSum(
        _ workout: HKWorkout, _ identifier: HKQuantityTypeIdentifier, unit: HKUnit
    ) -> Double? {
        guard let sum = workout.statistics(for: HKQuantityType(identifier))?.sumQuantity() else { return nil }
        let value = sum.doubleValue(for: unit)
        return value > 0 ? value : nil
    }
}


/// Reads the GPS route and the heart-rate readings of running workouts.
/// Both need their own HealthKit queries, so they run after the synchronous
/// serializer, and only for runs, which keeps every other workout small.
enum WorkoutDetails {
    static func needsDetails(_ sample: HKSample) -> Bool {
        (sample as? HKWorkout)?.workoutActivityType == .running
    }

    /// Throws when HealthKit can't be read (typically because the phone is
    /// locked), so a run is never queued without its route and the sync
    /// anchor stays where it was.
    static func enrich(_ dto: SampleDTO, workout: HKWorkout, store: HKHealthStore) async throws -> SampleDTO {
        var dto = dto
        let route = try await routePoints(for: workout, store: store)
        dto.route = route.isEmpty ? nil : route
        let heartRate = try await heartRatePoints(for: workout, store: store)
        dto.heartRateSeries = heartRate.isEmpty ? nil : heartRate
        return dto
    }

    static func routePoints(for workout: HKWorkout, store: HKHealthStore) async throws -> [RoutePoint] {
        let routes = try await HKSampleQueryDescriptor(
            predicates: [.workoutRoute(HKQuery.predicateForObjects(from: workout))],
            sortDescriptors: [SortDescriptor(\.startDate)]
        ).result(for: store)
        var points: [RoutePoint] = []
        for route in routes {
            for try await location in HKWorkoutRouteQueryDescriptor(route).results(for: store) {
                points.append(point(from: location))
            }
        }
        return points.sorted { $0.time < $1.time }
    }

    static func point(from location: CLLocation) -> RoutePoint {
        RoutePoint(
            time: rounded(location.timestamp.timeIntervalSince1970, places: 1),
            latitude: rounded(location.coordinate.latitude, places: 6),
            longitude: rounded(location.coordinate.longitude, places: 6),
            altitude: location.verticalAccuracy >= 0 ? rounded(location.altitude, places: 1) : nil,
            horizontalAccuracy: rounded(max(location.horizontalAccuracy, 0), places: 1)
        )
    }

    static func heartRatePoints(for workout: HKWorkout, store: HKHealthStore) async throws -> [HeartRatePoint] {
        let window = HKQuery.predicateForSamples(
            withStart: workout.startDate, end: workout.endDate, options: .strictStartDate
        )
        let samples = try await HKSampleQueryDescriptor(
            predicates: [.quantitySample(type: HKQuantityType(.heartRate), predicate: window)],
            sortDescriptors: [SortDescriptor(\.startDate)]
        ).result(for: store)
        let bpm = HKUnit.count().unitDivided(by: .minute())
        return samples.map {
            HeartRatePoint(
                time: rounded($0.startDate.timeIntervalSince1970, places: 1),
                bpm: rounded($0.quantity.doubleValue(for: bpm), places: 1)
            )
        }
    }

    private static func rounded(_ value: Double, places: Int) -> Double {
        let scale = pow(10, Double(places))
        return (value * scale).rounded() / scale
    }
}

