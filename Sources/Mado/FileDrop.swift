#if os(Linux)
import Foundation

func filePathsFromURIList(_ list: String) -> [String] {
    list.split(whereSeparator: \.isNewline).compactMap { line in
        guard !line.hasPrefix("#"),
              let uri = URLComponents(string: String(line)), uri.scheme?.lowercased() == "file",
              uri.host == nil || uri.host == "" || uri.host?.lowercased() == "localhost",
              uri.user == nil, uri.password == nil, uri.port == nil,
              uri.query == nil, uri.fragment == nil,
              let path = uri.percentEncodedPath.removingPercentEncoding,
              path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        return path
    }
}
#endif
