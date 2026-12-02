import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Logging
import TelemetryOutbox

public extension BucketWriterOptions {

	/// Call once per bucket and share the value: a second outbox on one directory throws `directoryInUse`.
	/// `client` serves only `load` queries and keeps the endpoint's URL and token from creation time.
	static func durable(
		endpoint: TelemetryEndpoint,
		org: String,
		bucket: String,
		outboxDirectory: URL,
		outboxConfiguration: DurableOutbox.Configuration = DurableOutbox.Configuration(),
		precision: InfluxDBClient.TimestampPrecision = InfluxDBClient.defaultTimestampPrecision,
		batchSize: Int = 5000,
		throttleInterval: UInt16 = 5,
		timeoutIntervalForRequest: TimeInterval = 60,
		timeoutIntervalForResource: TimeInterval = 60 * 5
	) throws -> BucketWriterOptions {
		let initial = endpoint.value
		let configuration = URLSessionConfiguration.ephemeral
		configuration.timeoutIntervalForRequest = timeoutIntervalForRequest
		configuration.timeoutIntervalForResource = timeoutIntervalForResource
		let logger = Logger(label: InfluxDBWriter.loggerLabel)
		let outbox = try DurableOutbox(
			directory: outboxDirectory,
			transport: InfluxDBWriteTransport(
				endpoint: endpoint,
				org: org,
				bucket: bucket,
				precision: precision,
				session: URLSession(configuration: configuration)
			),
			configuration: outboxConfiguration,
			onEvent: { event in
				switch event {
				case .delivered:
					break
				case let .retryScheduled(delay, error):
					logger.warning("InfluxDB write failed, retrying in \(Int(delay))s: `\(error)`")
				case let .dropped(bytes, error):
					logger.error("InfluxDB batch dropped (\(bytes) bytes): `\(error)`")
				case let .evicted(batches, bytes):
					logger.error("InfluxDB outbox full, evicted \(batches) oldest batches (\(bytes) bytes)")
				}
			}
		)
		var options = BucketWriterOptions(
			client: InfluxDBClient(
				url: initial.url.absoluteString,
				token: initial.influxDBToken ?? "",
				options: InfluxDBClient.InfluxDBOptions(
					precision: precision,
					timeoutIntervalForRequest: timeoutIntervalForRequest,
					timeoutIntervalForResource: timeoutIntervalForResource
				)
			),
			org: org,
			bucket: bucket,
			batchSize: batchSize,
			throttleInterval: throttleInterval,
			errorPolicy: .skip
		)
		options.outbox = outbox
		options.precision = precision
		return options
	}
}

public extension TelemetryEndpoint {

	static func influxDB(url: URL, token: String) -> TelemetryEndpoint {
		var value = TelemetryEndpoint.Value(url: url)
		value.influxDBToken = token
		return TelemetryEndpoint(value)
	}
}

public extension TelemetryEndpoint.Value {

	var influxDBToken: String? {
		get {
			guard let authorization, authorization.hasPrefix("Token ") else { return nil }
			return String(authorization.dropFirst("Token ".count))
		}
		set {
			authorization = newValue.map { "Token \($0)" }
		}
	}
}

/// Posts line-protocol batches to InfluxDB v2 `/api/v2/write` or a compatible listener (e.g. telegraf `influxdb_v2_listener`).
public struct InfluxDBWriteTransport: TelemetryTransport {

	private let http: HTTPTelemetryTransport

	public init(
		endpoint: TelemetryEndpoint,
		org: String,
		bucket: String,
		precision: InfluxDBClient.TimestampPrecision = InfluxDBClient.defaultTimestampPrecision,
		session: URLSession = URLSession(configuration: .ephemeral)
	) {
		http = HTTPTelemetryTransport(session: session) {
			let value = endpoint.value
			guard var components = URLComponents(url: value.url.appendingPathComponent("api/v2/write"), resolvingAgainstBaseURL: false) else {
				throw URLError(.badURL)
			}
			components.queryItems = [
				URLQueryItem(name: "org", value: org),
				URLQueryItem(name: "bucket", value: bucket),
				URLQueryItem(name: "precision", value: precision.rawValue),
			]
			guard let url = components.url else {
				throw URLError(.badURL)
			}
			var request = URLRequest(url: url)
			request.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
			request.setValue("application/json", forHTTPHeaderField: "Accept")
			for (name, header) in value.headers {
				request.setValue(header, forHTTPHeaderField: name)
			}
			return request
		}
	}

	public func deliver(_ batch: Data) async throws {
		try await http.deliver(batch)
	}
}

enum InfluxDBLineProtocol {

	/// Points that fail to encode are skipped and logged, so one bad value does not lose its batch.
	static func encode(_ points: ArraySlice<InfluxDBClient.Point>, precision: InfluxDBClient.TimestampPrecision) -> Data? {
		var lines: [String] = []
		lines.reserveCapacity(points.count)
		for point in points {
			do {
				if let line = try point.toLineProtocol(precision: precision) {
					lines.append(line)
				}
			} catch {
				Logger(label: InfluxDBWriter.loggerLabel).error("InfluxDB point skipped: `\(error)`")
			}
		}
		return lines.isEmpty ? nil : Data(lines.joined(separator: "\n").utf8)
	}
}
