import Foundation
import SwiftInfluxDBCore

struct HandlerID: Hashable, Sendable {

	var label: String
	var type: String
    var tags: [String: String]

	init(label: String, type: String, dimensions: [(String, String)], labelsAsTags: LabelsSet) {
		tags = [:]
		self.label = label
		self.type = type
		var fields: [(String, String)] = []
		for (key, value) in dimensions {
			if labelsAsTags.contains(key, in: label) {
				tags[key] = value
			} else {
				fields.append((key, value))
			}
		}
	}
}

extension HandlerID {

	/// Types whose value is a running total rather than a sample.
	static let accumulatingTypes: Set<String> = ["counter", "floating_counter"]
}

struct HandlerIDNoTags: Hashable {
    
    var label: String
    var type: String
}
