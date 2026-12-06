import Darwin
import Foundation

/// Why a project file could not be written. Codes only.
public enum ProjectConfigWriteError: Error, Sendable, Equatable {
    /// `<project>/.sylvr` is a symbolic link. It is never written through (S8 plan §3).
    case symlinkedSylvr
    /// The text is over the limit (`ProjectConfig.instructionsLimit`).
    case tooLarge
    /// A context entry is not a plain relative path.
    case invalidEntry
    /// Creating the folder or the file failed.
    case failed
}

/// Writes `<project>/.sylvr/` (S8 plan §3). Atomic: a temporary file in the same folder, then `rename(2)`.
public enum ProjectConfigWriter {
    /// Replaces `.sylvr/instructions.md`.
    public static func writeInstructions(_ text: String, in project: Project) throws {
        let data = Data(text.utf8)
        guard data.count <= ProjectConfig.instructionsLimit else { throw ProjectConfigWriteError.tooLarge }
        try write(data, name: "instructions.md", in: project)
    }

    /// Replaces `.sylvr/context.json` with the given relative paths, in order.
    public static func writeContextFiles(_ files: [String], in project: Project) throws {
        guard files.allSatisfy(ProjectFileReader.isSafeRelativePath) else { throw ProjectConfigWriteError.invalidEntry }
        struct ContextList: Encodable {
            let formatVersion: Int
            let files: [String]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(ContextList(formatVersion: ProjectConfig.contextListVersion, files: files))
        try write(data, name: "context.json", in: project)
    }

    private static func write(_ data: Data, name: String, in project: Project) throws {
        let folder = project.path + "/.sylvr"
        var info = stat()
        if lstat(folder, &info) == 0 {
            switch info.st_mode & S_IFMT {
            case S_IFDIR: break
            case S_IFLNK: throw ProjectConfigWriteError.symlinkedSylvr
            default: throw ProjectConfigWriteError.failed
            }
        } else {
            guard errno == ENOENT, mkdir(folder, 0o755) == 0 else { throw ProjectConfigWriteError.failed }
        }

        let temporary = folder + "/.tmp-" + UUID().uuidString
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
        guard descriptor >= 0 else { throw ProjectConfigWriteError.failed }
        do {
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            try handle.write(contentsOf: data)
        } catch {
            unlink(temporary)
            throw ProjectConfigWriteError.failed
        }
        guard rename(temporary, folder + "/" + name) == 0 else {
            unlink(temporary)
            throw ProjectConfigWriteError.failed
        }
    }
}
