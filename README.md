# swift-influxdb-telemetry

This library provides Swift-based tools for integrating InfluxDB with your application for metrics, logging, analytics and tracing purposes.

## Features

- **Metrics Collection**: Efficiently collects and batches metrics data to be written to InfluxDB.
- **Logging**: Configurable logging that writes directly to InfluxDB, using metadata tags for enhanced query performance.
- **Analytics**: Sends analytics data to InfluxDB for analysis and visualization.
- **Tracing**: Supports distributed tracing for monitoring and troubleshooting.
- **Batching and Throttling**: Supports batching and throttling to optimize data writing to InfluxDB.
- **Customizable Tagging**: Allows for flexible tagging to support diverse querying needs.

## Usage

### Setting Up Metrics Factory

```swift
import InfluxDBMetrics

MetricsSystem.bootstrap(
    InfluxDBMetricsFactory(
        url: "http://localhost:8086",
        token: "your-token",
        org: "your-org-name",
        bucket: "your-bucket-name",
        precision: .ms, // Optional
        batchSize: 5000, // Optional
        throttleInterval: 5, // Optional
        dimensionsLabelsAsTags: .all // Optional
    )
)
```

### Pre-write Aggregation

Opt-in per label: observations collapse into one point per label + type + dimensions until `flush()`.

```swift
let factory = InfluxDBMetricsFactory(
    writer: writer,
    aggregation: MetricsAggregation(
        labels: ["search_duration"],
        maxKeys: 5000, // reaching it flushes everything at once
        excludedDimensions: ["traceID"]
    )
)
// Call once per window, e.g. every 60 seconds, and `shutdown()` before the writer stops.
factory.aggregator?.flush()
```

Samples are written as `value` (mean), `min`, `max`, `count`; counters as `value` (running total), `sum`, `count`. `value`, `min`, `max` and `sum` keep the metric's field type, `count` is an integer. The point timestamp is the key's last observation.

### Setting Up Log Handler

```swift
import InfluxDBLogs

LoggingSystem.bootstrap { name in
    InfluxDBLogHandler(
        name: name,
        url: "http://localhost:8086",
        token: "your-token",
        org: "your-org-name",
        bucket: "your-bucket-name",
        precision: .ms, // Optional
        batchSize: 5000, // Optional
        throttleInterval: 5, // Optional
        metadataLabelsAsTags: .loggingDefault.union([.InfluxDBLogLabels.file]), // Optional
        logLevel: .info, // Optional
    )
}
```

### Setting Up Analytics

```swift
import InfluxDBAnalytics

AnalyticsSystem.bootstrap(
    InfluxDBAnalyticsHandler(
        url: "http://localhost:8086",
        token: "your-token",
        org: "your-org-name",
        bucket: "your-bucket-name",
        precision: .ms, // Optional
        batchSize: 5000, // Optional
        throttleInterval: 5, // Optional
        parametersLabelsAsTags: .analyticsDefault.union([.InfluxDBAnalyticsLabels.file]), // Optional
    )
)
```

### Setting Up Tracing

```swift
import InfluxDBTracing

InstrumentationSystem.bootstrap(
    InfluxDBTracer(
        url: "http://localhost:8086",
        token: "your-token",
        org: "your-org-name",
        bucket: "your-bucket-name",
        precision: .ms, // Optional
        batchSize: 5000, // Optional
        throttleInterval: 5, // Optional
    )
)
```

### Writing Metrics, Logs, Analytics and Traces

```swift
// Metrics
Counter(label: "page_views", dimensions: ["type": "homepage"]).increment()

// Analytics
Analytics().send("page_view", parameters: ["type": "homepage"])

// Logs
Logger(label: "app").error("Something went wrong!")

// Traces
withSpan("operation") { span in
    // Perform operation
}
```

### Durable Delivery

Opt-in: batches are stored on disk and survive offline periods and app kills. A batch is deleted on 2xx, retried with backoff on network errors, 408, 429 and 5xx, and dropped on other 4xx. The oldest batches are evicted past `maxBytes`.

```swift
// URL and token can change at runtime, e.g. from remote config; batches already on disk follow.
let endpoint = TelemetryEndpoint.influxDB(url: URL(string: "https://example.com/telemetry")!, token: "your-token")
// Once per bucket: every handler writing to it shares these options.
let options = try BucketWriterOptions.durable(
    endpoint: endpoint,
    org: "your-org-name",
    bucket: "your-bucket-name",
    outboxDirectory: applicationSupport.appendingPathComponent("influxdb-outbox")
)
AnalyticsSystem.bootstrap(InfluxDBAnalyticsHandler(options: options))

endpoint.update {
    $0.url = newURL
    $0.influxDBToken = newToken
}
await options.outbox?.retryNow() // on network regain, or use NetworkRegainTrigger
await options.flush() // before the app is suspended: buffered points reach the disk
```

## Installation

1. [Swift Package Manager](https://github.com/apple/swift-package-manager)

Create a `Package.swift` file.
```swift
// swift-tools-version:5.9
import PackageDescription

let package = Package(
  name: "SomeProject",
  dependencies: [
    .package(url: "https://github.com/dankinsoid/swift-influxdb-telemetry.git", from: "1.10.0")
  ],
  targets: [
    .target(
        name: "SomeProject",
        dependencies: [
            .product(name: "InfluxDBLogs", package: "swift-influxdb-telemetry"),
            .product(name: "InfluxDBAnalytics", package: "swift-influxdb-telemetry"),
            .product(name: "InfluxDBMetrics", package: "swift-influxdb-telemetry"),
            .product(name: "InfluxDBTracing", package: "swift-influxdb-telemetry")
       ]
    )
  ]
)
```
```ruby
$ swift build
```

## Author

dankinsoid, voidilov@gmail.com

## License

swift-influxdb-telemetry is available under the MIT license. See the LICENSE file for more info.
