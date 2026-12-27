import CMPV
import Foundation

extension RandomAccessCollection {

    // Validate every native entry, but share the published array while the
    // projected values match. Invalid entries don't consume an output slot.
    func compactMap<Value: Equatable>(reusing previous: [Value], _ transform: (Element) -> Value?) -> [Value] {
        var matched = 0
        var result: [Value] = []
        for entry in self {
            guard let value = transform(entry) else { continue }

            if result.isEmpty {
                if matched < previous.count, previous[matched] == value {
                    matched += 1
                    continue
                }
                result.reserveCapacity(count)
                result.append(contentsOf: previous.prefix(matched))
            }
            result.append(value)
        }
        if !result.isEmpty {
            return result
        }
        return matched == previous.count ? previous : Array(previous.prefix(matched))
    }
}

/// A Swift copy of an `mpv_node`, independent of C pointer lifetimes.
/// Copy event nodes before reading the next event, which invalidates them.
package enum MPVNodeValue: Equatable, Sendable {

    case none
    case string(String)
    case bool(Bool)
    case integer(Int64)
    case double(Double)
    case array([MPVNodeValue])
    case map([String: MPVNodeValue])
    case data(Data)

    package var stringValue: String? {
        guard case let .string(value) = self else { return nil }

        return value
    }

    package var boolValue: Bool? {
        switch self {
        case let .bool(value):
            value
        case let .integer(value):
            value != 0
        default:
            nil
        }
    }

    package var integerValue: Int64? {
        switch self {
        case let .integer(value):
            return value

        case let .double(value):
            guard value.isFinite,
                  value >= -9_223_372_036_854_775_808.0,
                  value < 9_223_372_036_854_775_808.0
            else { return nil }

            return Int64(value)

        default:
            return nil
        }
    }

    package var doubleValue: Double? {
        switch self {
        case let .double(value):
            value
        case let .integer(value):
            Double(value)
        default:
            nil
        }
    }

    package var arrayValue: [MPVNodeValue]? {
        guard case let .array(value) = self else { return nil }

        return value
    }

    package var mapValue: [String: MPVNodeValue]? {
        guard case let .map(value) = self else { return nil }

        return value
    }

    /// Property events store scalar values directly, whereas NODE events
    /// point to an mpv_node. Both pointers expire at the next event read.
    package init?(copying property: mpv_event_property) {
        guard let data = property.data else { return nil }

        switch property.format {
        case MPV_FORMAT_STRING:
            guard let value = data.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee else { return nil }

            self = .string(String(cString: value))

        case MPV_FORMAT_DOUBLE:
            self = .double(data.assumingMemoryBound(to: Double.self).pointee)

        case MPV_FORMAT_INT64:
            self = .integer(data.assumingMemoryBound(to: Int64.self).pointee)

        case MPV_FORMAT_FLAG:
            self = .bool(data.assumingMemoryBound(to: Int32.self).pointee != 0)

        case MPV_FORMAT_NODE:
            self.init(copying: data.assumingMemoryBound(to: mpv_node.self).pointee)

        default:
            return nil
        }
    }

    package init(copying node: mpv_node) {
        switch node.format {
        case MPV_FORMAT_STRING, MPV_FORMAT_OSD_STRING:
            if let string = node.u.string {
                self = .string(String(cString: string))
            } else {
                self = .none
            }

        case MPV_FORMAT_FLAG:
            self = .bool(node.u.flag != 0)

        case MPV_FORMAT_INT64:
            self = .integer(node.u.int64)

        case MPV_FORMAT_DOUBLE:
            self = .double(node.u.double_)

        case MPV_FORMAT_NODE_ARRAY, MPV_FORMAT_NODE_MAP:
            guard let listPointer = node.u.list else {
                self = node.format == MPV_FORMAT_NODE_MAP ? .map([:]) : .array([])
                return
            }

            let list = listPointer.pointee
            let count = max(0, Int(list.num))

            if node.format == MPV_FORMAT_NODE_MAP {
                var result: [String: MPVNodeValue] = [:]
                result.reserveCapacity(count)

                guard let values = list.values, let keys = list.keys else {
                    self = .map(result)
                    return
                }

                for index in 0 ..< count {
                    guard let key = keys.advanced(by: index).pointee else { continue }

                    result[String(cString: key)] = MPVNodeValue(
                        copying: values.advanced(by: index).pointee
                    )
                }

                self = .map(result)
            } else {
                guard let values = list.values else {
                    self = .array([])
                    return
                }

                self = .array((0 ..< count).map { index in
                    MPVNodeValue(copying: values.advanced(by: index).pointee)
                })
            }

        case MPV_FORMAT_BYTE_ARRAY:
            guard let byteArray = node.u.ba?.pointee,
                  let bytes = byteArray.data,
                  byteArray.size > 0
            else {
                self = .data(Data())
                return
            }

            self = .data(Data(bytes: bytes, count: byteArray.size))

        default:
            self = .none
        }
    }
}

// Inspect only the fields a snapshot needs. Borrowed nodes and pointers
// expire with their parent property or command reply.
extension mpv_node {

    var scalar: MPVNodeValue {
        switch format {
        case MPV_FORMAT_DOUBLE, MPV_FORMAT_INT64, MPV_FORMAT_FLAG: MPVNodeValue(copying: self)
        default: .none
        }
    }

    var borrowedString: UnsafePointer<CChar>? {
        guard format == MPV_FORMAT_STRING || format == MPV_FORMAT_OSD_STRING, let string = u.string else { return nil }

        return UnsafePointer(string)
    }

    var borrowedArray: UnsafeBufferPointer<mpv_node>? {
        guard format == MPV_FORMAT_NODE_ARRAY else { return nil }
        guard let list = u.list?.pointee, list.num > 0, let values = list.values else {
            return UnsafeBufferPointer(start: nil, count: 0)
        }

        return UnsafeBufferPointer(start: values, count: Int(list.num))
    }

    // Native maps are small. Search backwards to keep the same last-value
    // semantics as a copied dictionary, without allocating a string per key.
    func field(_ key: UnsafePointer<CChar>) -> mpv_node? {
        guard format == MPV_FORMAT_NODE_MAP, let list = u.list?.pointee, list.num > 0,
              let keys = list.keys, let values = list.values else { return nil }

        for index in (0 ..< Int(list.num)).reversed() {
            guard let name = keys[index], name.pointee == key.pointee else { continue }

            if strcmp(name, key) == 0 {
                return values[index]
            }
        }
        return nil
    }
}
