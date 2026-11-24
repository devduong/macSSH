//
//  FileRepositoryProtocol.swift
//  macSSH
//
//  Protocol for SFTP file operations
//

import Foundation

protocol FileRepositoryProtocol: Sendable {
    /// Lists files in a directory
    func listFiles(at path: String) async throws -> [RemoteFile]

    /// Gets file attributes
    func getFileInfo(at path: String) async throws -> RemoteFile

    /// Creates a directory
    func createDirectory(at path: String) async throws

    /// Creates multiple directories efficiently
    func createDirectories(at paths: [String]) async throws

    /// Creates an empty file
    func createFile(at path: String) async throws

    /// Deletes a file or directory
    func delete(at path: String, isDirectory: Bool) async throws

    /// Deletes multiple regular files efficiently
    func deleteFiles(at paths: [String]) async throws

    /// Renames a file or directory
    func rename(from sourcePath: String, to destinationPath: String) async throws

    /// Copies a file or directory
    func copy(from sourcePath: String, to destinationPath: String, isDirectory: Bool) async throws

    /// Moves a file or directory
    func move(from sourcePath: String, to destinationPath: String) async throws

    /// Downloads a file to local storage
    func download(remotePath: String, to localURL: URL) async throws

    /// Downloads a file to local storage with progress reporting
    func download(remotePath: String, to localURL: URL, progress: TransferProgressHandler?) async throws

    /// Downloads a file to local storage with optional multi-stream concurrency override
    func download(remotePath: String, to localURL: URL, streamCount: Int?, progress: TransferProgressHandler?) async throws

    /// Sets preferred maximum concurrent transfer streams on the underlying session
    func setPreferredMaxStreams(_ count: Int) async

    /// Uploads a file from local storage
    func upload(localURL: URL, to remotePath: String) async throws

    /// Uploads a file from local storage with progress reporting
    func upload(localURL: URL, to remotePath: String, progress: TransferProgressHandler?) async throws

    /// Reads file content as string (for text files)
    func readFileContent(at path: String) async throws -> String

    /// Writes string content to a file
    func writeFileContent(_ content: String, to path: String) async throws

    /// Gets the real path (resolves symlinks and ~)
    func getRealPath(at path: String) async throws -> String
}

extension FileRepositoryProtocol {
    func setPreferredMaxStreams(_ count: Int) async {}

    func deleteFiles(at paths: [String]) async throws {
        for path in paths {
            try Task.checkCancellation()
            try await delete(at: path, isDirectory: false)
        }
    }

    func createDirectories(at paths: [String]) async throws {
        for path in paths {
            try Task.checkCancellation()
            try? await createDirectory(at: path)
        }
    }

    func download(
        remotePath: String,
        to localURL: URL,
        streamCount: Int?,
        progress: TransferProgressHandler?
    ) async throws {
        try await download(remotePath: remotePath, to: localURL, progress: progress)
    }
}
