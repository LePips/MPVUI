import Foundation
import Libmpv

// Nest the read closures so all borrowed strings and child nodes stay alive.
enum NativeNodeFixture {

    static func double(_ value: Double) -> mpv_node {
        var node = mpv_node()
        node.format = MPV_FORMAT_DOUBLE
        node.u.double_ = value
        return node
    }

    static func integer(_ value: Int64) -> mpv_node {
        var node = mpv_node()
        node.format = MPV_FORMAT_INT64
        node.u.int64 = value
        return node
    }

    static func withString<T>(_ value: String, _ read: (mpv_node) throws -> T) rethrows -> T {
        var bytes = value.utf8CString
        return try bytes.withUnsafeMutableBufferPointer { buffer in
            var node = mpv_node()
            node.format = MPV_FORMAT_STRING
            node.u.string = buffer.baseAddress
            return try read(node)
        }
    }

    static func withList<T>(_ entries: [mpv_node], keys: [String]? = nil, _ read: (mpv_node) throws -> T) rethrows -> T {
        precondition(keys == nil || keys?.count == entries.count)
        var values = entries
        var names: [UnsafeMutablePointer<CChar>?] = keys?.map { strdup($0) } ?? []
        defer { names.forEach { free($0) } }

        return try names.withUnsafeMutableBufferPointer { fields in
            try values.withUnsafeMutableBufferPointer { buffer in
                var list = mpv_node_list(num: Int32(buffer.count), values: buffer.baseAddress, keys: keys == nil ? nil : fields.baseAddress)
                return try withUnsafeMutablePointer(to: &list) { pointer in
                    var node = mpv_node()
                    node.format = keys == nil ? MPV_FORMAT_NODE_ARRAY : MPV_FORMAT_NODE_MAP
                    node.u.list = pointer
                    return try read(node)
                }
            }
        }
    }
}
