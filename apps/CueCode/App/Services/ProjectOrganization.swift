import Foundation

struct ProjectFolder: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let name: String
}

enum ProjectOrganizationError: LocalizedError {
    case deletedProject, missingFolder, emptyFolderName, invalidData

    var errorDescription: String? {
        switch self {
        case .deletedProject: return "This project has been deleted."
        case .missingFolder: return "This folder is no longer available."
        case .emptyFolderName: return "Enter a folder name."
        case .invalidData: return "The project organization data could not be read."
        }
    }
}

/// Organization changes do not require downloading a show or any of its media.
/// A permanent tombstone wins over every rename, move, or stale device checkpoint.
struct ProjectOrganization: Codable, Equatable, Sendable {
    private struct Change<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
        let sequence: UInt64
        let id: UUID
        let value: Value

        func newest(_ other: Self) -> Self {
            if sequence == other.sequence { return id.uuidString >= other.id.uuidString ? self : other }
            return sequence > other.sequence ? self : other
        }
    }

    private var version = 1
    private var sequence: UInt64 = 0
    private var names: [UUID: Change<String>] = [:]
    private var memberships: [UUID: Change<UUID?>] = [:]
    private var deletedFolders = Set<UUID>()
    private(set) var deletedProjectIDs = Set<UUID>()

    var folders: [ProjectFolder] {
        names.compactMap { id, name in deletedFolders.contains(id) ? nil : ProjectFolder(id: id, name: name.value) }
            .sorted { lhs, rhs in
                let order = lhs.name.localizedStandardCompare(rhs.name)
                return order == .orderedSame ? lhs.id.uuidString < rhs.id.uuidString : order == .orderedAscending
            }
    }

    func folderID(for project: UUID) -> UUID? {
        guard !deletedProjectIDs.contains(project), let folder = memberships[project]?.value,
              names[folder] != nil, !deletedFolders.contains(folder) else { return nil }
        return folder
    }

    private mutating func change<T>(_ value: T) throws -> Change<T> {
        guard sequence < UInt64.max else { throw ProjectOrganizationError.invalidData }
        sequence += 1
        return Change(sequence: sequence, id: UUID(), value: value)
    }

    mutating func createFolder(id: UUID, named name: String) throws {
        guard names[id] == nil, !deletedFolders.contains(id) else { throw ProjectOrganizationError.missingFolder }
        try setName(name, for: id)
    }

    mutating func renameFolder(_ id: UUID, to name: String) throws {
        guard names[id] != nil, !deletedFolders.contains(id) else { throw ProjectOrganizationError.missingFolder }
        try setName(name, for: id)
    }

    private mutating func setName(_ name: String, for id: UUID) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ProjectOrganizationError.emptyFolderName }
        if names[id]?.value != trimmed { names[id] = try change(trimmed) }
    }

    mutating func deleteFolder(_ id: UUID) {
        deletedFolders.insert(id)
        names.removeValue(forKey: id)
    }

    mutating func moveProject(_ id: UUID, to folderID: UUID?) throws {
        guard !deletedProjectIDs.contains(id) else { throw ProjectOrganizationError.deletedProject }
        if let folderID, names[folderID] == nil || deletedFolders.contains(folderID) { throw ProjectOrganizationError.missingFolder }
        if self.folderID(for: id) != folderID { memberships[id] = try change(folderID) }
    }

    /// A project import is staged under an unused UUID before it becomes visible.
    /// Discard its unpublished move if the document commit never happened.
    mutating func discardUnpublishedMembership(for id: UUID) {
        memberships.removeValue(forKey: id)
    }

    mutating func deleteProject(_ id: UUID) {
        deletedProjectIDs.insert(id)
        memberships.removeValue(forKey: id)
    }

    func merging(_ other: Self) throws -> Self {
        guard version == 1, other.version == 1 else { throw LocalLibraryError.unsupportedVersion }
        var result = self
        result.sequence = max(sequence, other.sequence)
        result.deletedProjectIDs.formUnion(other.deletedProjectIDs)
        result.deletedFolders.formUnion(other.deletedFolders)
        result.names.merge(other.names) { $0.newest($1) }
        result.memberships.merge(other.memberships) { $0.newest($1) }
        for id in result.deletedFolders { result.names.removeValue(forKey: id) }
        for id in result.deletedProjectIDs { result.memberships.removeValue(forKey: id) }
        guard result.names.values.allSatisfy({ !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.sequence <= result.sequence }),
              result.memberships.values.allSatisfy({ $0.sequence <= result.sequence }) else { throw ProjectOrganizationError.invalidData }
        return result
    }
}
