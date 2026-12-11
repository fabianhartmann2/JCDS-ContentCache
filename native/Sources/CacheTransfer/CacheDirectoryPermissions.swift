import Darwin
import Foundation
import PlatformIPC

enum CacheDirectoryPermissions {
    private static let ownedChildren = ["packages", "index", "temp"]
    private static let writePermissions = [
        ACL_ADD_FILE, ACL_ADD_SUBDIRECTORY, ACL_DELETE, ACL_DELETE_CHILD,
        ACL_WRITE_ATTRIBUTES, ACL_WRITE_EXTATTRIBUTES, ACL_WRITE_SECURITY, ACL_CHANGE_OWNER,
    ]

    static func prepare(_ path: String, cacheRoot: String) throws {
        if mkdir(path, 0o700) != 0 && errno != EEXIST {
            if errno == EACCES || errno == EPERM { throw CacheFolderIssue(path: path, reason: .accessDenied) }
            throw CacheError.invalidStore
        }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == EACCES || errno == EPERM { throw CacheFolderIssue(path: path, reason: .accessDenied) }
            throw CacheError.invalidStore
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw CacheError.invalidStore }
        guard info.st_uid == geteuid() else { throw CacheFolderIssue(path: path, reason: .ownership) }
        let writableACL = try writeRules(on: fd, remove: false)
        if info.st_mode & 0o7777 != 0o700 || writableACL {
            throw CacheFolderIssue(path: path, reason: .permissions, repairable: allowsRepair(path, cacheRoot: cacheRoot))
        }
    }

    static func repair(_ path: String, cacheRoot: String) throws {
        guard allowsRepair(path, cacheRoot: cacheRoot) else { throw CacheSettingsError.folderRepair }
        let fd = openOwned(path)
        guard fd >= 0 else { throw CacheSettingsError.folderRepair }
        defer { close(fd) }
        // Restore app-private mode while retaining read-only ACL entries.
        guard fchmod(fd, 0o700) == 0 else { throw CacheSettingsError.folderRepair }
        _ = try writeRules(on: fd, remove: true)
    }

    private static func allowsRepair(_ path: String, cacheRoot: String) -> Bool {
        let defaultRoot = CacheSetting.cacheRoot.defaultValue?.string
        let targets = [cacheRoot] + ownedChildren.map { cacheRoot + "/" + $0 }
        if cacheRoot == defaultRoot {
            let parent = URL(fileURLWithPath: cacheRoot).deletingLastPathComponent().path
            return (path == parent || targets.contains(path)) && isOwned(path)
        }
        // A custom location must already have the cache's own directory
        // structure before the service can change permissions there.
        return targets.contains(path) && targets.allSatisfy(isOwned)
    }

    private static func isOwned(_ path: String) -> Bool {
        let fd = openOwned(path)
        guard fd >= 0 else { return false }
        close(fd)
        return true
    }

    private static func openOwned(_ path: String) -> Int32 {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return -1 }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid() else {
            close(fd)
            return -1
        }
        return fd
    }

    private static func writeRules(on fd: Int32, remove: Bool) throws -> Bool {
        guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else {
            if errno == ENOENT || errno == ENOTSUP { return false }
            throw CacheSettingsError.folderRepair
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        var selector = ACL_FIRST_ENTRY
        var changed = false
        while acl_get_entry(acl, Int32(selector.rawValue), &entry) == 0, let entry {
            selector = ACL_NEXT_ENTRY
            var tag: acl_tag_t = ACL_UNDEFINED_TAG
            guard acl_get_tag_type(entry, &tag) == 0 else { throw CacheSettingsError.folderRepair }
            guard tag == ACL_EXTENDED_ALLOW else { continue }
            var permissions: acl_permset_t?
            guard acl_get_permset(entry, &permissions) == 0, let permissions else { throw CacheSettingsError.folderRepair }
            for permission in writePermissions where acl_get_perm_np(permissions, permission) == 1 {
                guard remove else { return true }
                guard acl_delete_perm(permissions, permission) == 0 else { throw CacheSettingsError.folderRepair }
                changed = true
            }
        }
        if changed && acl_set_fd_np(fd, acl, ACL_TYPE_EXTENDED) != 0 { throw CacheSettingsError.folderRepair }
        return changed
    }
}
