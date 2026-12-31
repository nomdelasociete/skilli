import Foundation

/// A picture an export names by its path, read where Raycast keeps its own
/// and nowhere else: the file is somebody else's, and could name any
/// picture of the user's.
public enum ImportPicture {
    /// Raycast's storage, from the home folder. It is not sandboxed: no
    /// container of its own, and macOS would ask the user before skil.li
    /// read one.
    static let roots = [["Library", "Application Support", "com.raycast.macos"]]

    /// An absolute path under one of `roots`, as written: no "..", no empty
    /// or "." part. Nothing on disk is looked at.
    static func isAllowed(_ path: String, home: String) -> Bool {
        let home = home.hasSuffix("/") ? String(home.dropLast()) : home
        guard path.hasPrefix(home + "/"), !path.unicodeScalars.contains("\0") else { return false }
        let parts = path.dropFirst(home.count + 1).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.contains(where: { ["", ".", ".."].contains($0) }) else { return false }
        return roots.contains { parts.count > $0.count && parts.starts(with: $0) }
    }

    /// Its bytes, `limit` at most. A link anywhere on the way is refused by
    /// the open itself (`O_NOFOLLOW_ANY`), before what it leads to is
    /// touched: a link to the Desktop never makes macOS ask in skil.li's
    /// name.
    public static func read(_ path: String, home: String = FileManager.default.homeDirectoryForCurrentUser.path,
                            limit: Int = ClipboardPolicy.pictureLimit) -> ImportPlan.PictureFile {
        guard isAllowed(path, home: home) else { return .elsewhere }
        // Without waiting: a pipe there would never answer.
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            return switch errno {
            case ENOENT, ENOTDIR: .missing
            case ELOOP: .elsewhere
            default: .unreadable
            }
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return .unreadable }
        guard info.st_mode & S_IFMT == S_IFREG else { return .elsewhere }
        guard info.st_size <= limit else { return .tooLarge }
        guard let data = try? handle.read(upToCount: limit + 1) ?? Data() else { return .unreadable }
        return data.count > limit ? .tooLarge : .data(data)
    }
}
