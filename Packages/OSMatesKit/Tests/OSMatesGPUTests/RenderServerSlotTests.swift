import Darwin
import Foundation
import OSMatesPlatform
import Testing

@testable import OSMatesGPU
@testable import OSMatesVirgl

// Each slot's container is its own, which emptying leaves without a file a context wrote, and which may hold so much on
// disk (ADR-0255).
extension RenderServerSandboxTests {
    // The folders App Sandbox lets it write, and what opening the test's files gave. When planting, each folder gets a
    // file first, and the first a folder; when locking, no one may remove the file or read the folder.
    static let looking = """
        #include <errno.h>
        #include <fcntl.h>
        #include <stdio.h>
        #include <string.h>
        #include <sys/stat.h>
        #include <unistd.h>

        static int opened(const char *path) {
            int file = open(path, O_RDONLY);
            if (file < 0)
                return errno;
            close(file);
            return 0;
        }

        __attribute__((constructor)) static void look(void) {
            char cache[1024], user[1024], temp[1024], path[2048];
            confstr(_CS_DARWIN_USER_CACHE_DIR, cache, sizeof(cache));
            confstr(_CS_DARWIN_USER_DIR, user, sizeof(user));
            strlcpy(temp, user, sizeof(temp));
            char *zero = strstr(temp, "/0/");
            if (zero)
                zero[1] = 'T';
            mkdir(temp, 0700);
            const char *folders[] = { cache, user, temp, getenv("HOME") };
            for (int i = 0; i < 4; i++) {
        #ifdef PLANT
                snprintf(path, sizeof(path), "%s/planted", folders[i]);
                int file = open(path, O_CREAT | O_WRONLY, 0600);
                write(file, "planted", 7);
                close(file);
                if (LOCK)
                    chflags(path, UF_IMMUTABLE);
                if (i == 0) {
                    snprintf(path, sizeof(path), "%s/folder", folders[i]);
                    mkdir(path, 0700);
                    strlcat(path, "/planted", sizeof(path));
                    close(open(path, O_CREAT | O_WRONLY, 0600));
                    path[strlen(path) - strlen("/planted")] = 0;
                    if (LOCK)
                        chmod(path, 0);
                }
        #endif
                dprintf(own_socket(), "%s ", folders[i]);
            }
            const char *files[] = { LOOK };
            for (size_t i = 0; i < sizeof(files) / sizeof(*files); i++)
                dprintf(own_socket(), " %d", opened(files[i]));
            dprintf(own_socket(), "\\n");
        }
        """

    // Writes 512 MiB to its cache folder once asked, then waits to be ended.
    static let filling = """
        #include <fcntl.h>
        #include <stdio.h>
        #include <string.h>
        #include <unistd.h>

        __attribute__((constructor)) static void fill(void) {
            dprintf(own_socket(), "ready\\n");
            char line[8];
            read(own_socket(), line, sizeof(line));
            char path[1024];
            confstr(_CS_DARWIN_USER_CACHE_DIR, path, sizeof(path));
            strlcat(path, "filling", sizeof(path));
            int file = open(path, O_CREAT | O_WRONLY | O_TRUNC, 0600);
            static char block[1 << 20];
            memset(block, 1, sizeof(block));
            int written = 0;
            for (; written < 512 && write(file, block, sizeof(block)) == sizeof(block); written++)
                if (written % 64 == 63)
                    fsync(file);
            close(file);
            sleep(5);
            dprintf(own_socket(), "filled %d\\n", written);
        }
        """

    // Its limit on open files.
    static let counting = """
        #include <stdio.h>
        #include <sys/resource.h>

        __attribute__((constructor)) static void count(void) {
            struct rlimit files;
            getrlimit(RLIMIT_NOFILE, &files);
            dprintf(own_socket(), "%lld %lld\\n", (long long)files.rlim_cur, (long long)files.rlim_max);
        }
        """

    struct Look {
        var folders: [String]
        var opened: [Int32]
        var planted: [String] { folders.map { "\($0)/planted" } + ["\(folders[0])/folder"] }
    }

    static func look(
        _ server: RenderServer, slot: Int, plant: Bool = false, lock: Bool = false, files: [String] = ["/none"],
        diskLimit: UInt64 = RenderServer.diskLimit
    ) async throws -> Look {
        let looks = files.map { "\"\($0)\"" }.joined(separator: ",")
        let flags = (plant ? ["-DPLANT", "-DLOCK=\(lock ? 1 : 0)"] : []) + ["-DLOOK=\(looks)"]
        let context = try await ProbedContext(looking, flags: flags, in: server, slot: slot, diskLimit: diskLimit)
        defer { context.stop() }
        let words = context.report.split(separator: " ").map(String.init)
        try #require(words.count == 4 + files.count, "\(context.report)")
        return Look(folders: Array(words.prefix(4)), opened: words.dropFirst(4).map { Int32($0) ?? -1 })
    }

    static func bundle(_ name: String) throws -> (server: RenderServer, folder: URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-\(name)-\(UUID().uuidString)")
        let server = try RenderServerBundle.make(in: folder, identifier: "\(RenderServerBundle.identifier).\(name)")
        return (server, folder)
    }

    @Test func keepsEachSlotsFilesApartAndEmptiesThem() async throws {
        let (server, folder) = try Self.bundle("Slots")
        defer { try? FileManager.default.removeItem(at: folder) }
        for slot in [0, 1] {
            try server.empty(slot: slot)
        }
        let files = try await Self.look(server, slot: 0, plant: true).planted
        let again = try await Self.look(server, slot: 0, files: files)
        #expect(again.opened == [0, 0, 0, 0, 0], "what the slot's contexts wrote stays for its next ones")
        let other = try await Self.look(server, slot: 1, files: files)
        #expect(Set(other.planted).isDisjoint(with: files), "another slot has folders of its own")
        #expect(other.opened == [EPERM, EPERM, EPERM, EPERM, EPERM], "and no way into the first's")
        _ = try await Self.look(server, slot: 0, plant: true, lock: true)
        try server.empty(slot: 0)
        let emptied = try await Self.look(server, slot: 0, files: files)
        #expect(emptied.opened == [ENOENT, ENOENT, ENOENT, ENOENT, ENOENT])
    }

    @Test func emptiesASlotOverItsLimitAsItStarts() async throws {
        let (server, folder) = try Self.bundle("Full")
        defer { try? FileManager.default.removeItem(at: folder) }
        try server.empty(slot: 0)
        let files = try await Self.look(server, slot: 0, plant: true).planted
        let kept = try await Self.look(server, slot: 0, files: files, diskLimit: 1 << 30)
        #expect(kept.opened == [0, 0, 0, 0, 0])
        let emptied = try await Self.look(server, slot: 0, files: files, diskLimit: 1)
        #expect(emptied.opened == [ENOENT, ENOENT, ENOENT, ENOENT, ENOENT])
    }

    // A quarter of the Mac's descriptors for a server's contexts, 8192 at most and 256 at least for each.
    @Test func sharesAQuarterOfTheMacsFilesAmongContexts() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-files-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let server = try RenderServerBundle.make(in: folder)
        var macFiles: Int32 = 0
        var size = MemoryLayout<Int32>.size
        try #require(sysctlbyname("kern.maxfiles", &macFiles, &size, nil, 0) == 0)
        var left = Int(macFiles) / 4
        var wanted: [String] = []
        var files = 0
        repeat {
            files = min(max(left, 256), 8192)
            left -= min(left, files)
            wanted.append("\(files) \(files)")
        } while files > 256
        try #require(wanted.count <= 32)
        let contexts = try await ProbedContext(Self.counting, in: server, contexts: wanted.count)
        defer { contexts.stop() }
        #expect(contexts.reports == wanted)
    }

    @Test func endsTheContextsOfASlotThatFillsTheDisk() async throws {
        let (server, folder) = try Self.bundle("Filling")
        defer { try? FileManager.default.removeItem(at: folder) }
        try server.empty(slot: 0)
        let context = try await ProbedContext(Self.filling, in: server, slot: 0, diskLimit: 64 << 20)
        defer { context.stop() }
        #expect(context.report == "ready")
        let answer = try await context.untilEnded(after: "fill")
        #expect(answer.closed && answer.text.isEmpty, "the server ended it before it wrote all: \(answer.text)")
        let filled = try await Self.look(server, slot: 0).folders[0] + "filling"
        let after = try await Self.look(server, slot: 0, files: [filled])
        #expect(after.opened == [ENOENT])
    }
}
