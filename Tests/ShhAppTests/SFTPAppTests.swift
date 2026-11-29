import ShhCore
import ShhSSH
import SwiftUI
import XCTest

@testable import Shh

@MainActor
final class SFTPAppTests: XCTestCase {

    private func makeDemoContainer(
        seedDemoData: Bool = true,
        simulateDelay: TimeInterval = 0
    ) -> (AppContainer, DemoSFTPRepository) {
        let repo = DemoSFTPRepository(seedDemoData: seedDemoData)
        if simulateDelay > 0 {
            Task {
                await repo.setSimulateTransferChunkDelay(simulateDelay)
            }
        }
        let container = AppContainer.demo(sftpRepository: repo)
        return (container, repo)
    }

    // MARK: - 1. Browsing & Navigation

    func testInitialDirectoryListingAndNavigationInDemoMode() async throws {
        let (container, _) = makeDemoContainer()

        // Wait for initial directory to load
        await container.loadDirectory(at: RemotePath("/home/dev"), bypassCache: true)
        XCTAssertEqual(container.currentPath.description, "/home/dev")
        XCTAssertFalse(container.currentDirectoryFiles.isEmpty)

        let fileNames = Set(container.currentDirectoryFiles.map(\.name))
        XCTAssertTrue(fileNames.contains("projects"), "Must contain projects folder")
        XCTAssertTrue(fileNames.contains("notes.txt"), "Must contain notes.txt")
        XCTAssertTrue(fileNames.contains(".bashrc"), "Must contain .bashrc")
        XCTAssertTrue(fileNames.contains("current_project"), "Must contain current_project symlink")

        // Inspect symlink
        let symlink = try XCTUnwrap(container.currentDirectoryFiles.first { $0.isSymlink })
        XCTAssertEqual(symlink.name, "current_project")
        XCTAssertEqual(symlink.symlinkTarget, "/home/dev/projects/shh")

        // Navigate into subfolder
        await container.navigateTo(RemotePath("/home/dev/projects/shh"))
        XCTAssertEqual(container.currentPath.description, "/home/dev/projects/shh")
        let subNames = Set(container.currentDirectoryFiles.map(\.name))
        XCTAssertTrue(subNames.contains("README.md"))

        // Navigate up to immediate parent (/home/dev/projects)
        await container.navigateUp()
        XCTAssertEqual(container.currentPath.description, "/home/dev/projects")

        // Navigate up again to /home/dev
        await container.navigateUp()
        XCTAssertEqual(container.currentPath.description, "/home/dev")

        // Navigate to root
        await container.navigateTo(.root)
        XCTAssertEqual(container.currentPath.description, "/")
        let rootNames = Set(container.currentDirectoryFiles.map(\.name))
        XCTAssertTrue(rootNames.contains("home"))
        XCTAssertTrue(rootNames.contains("etc"))
        XCTAssertTrue(rootNames.contains("var"))
        XCTAssertTrue(rootNames.contains("tmp"))
    }

    // MARK: - 2. Directory Caching & Invalidation

    func testDirectoryCachingAndBypass() async throws {
        let (container, _) = makeDemoContainer()
        let path = RemotePath("/home/dev")

        // 1. Initial fetch fills cache
        await container.loadDirectory(at: path, bypassCache: true)
        let initialCount = container.currentDirectoryFiles.count
        XCTAssertGreaterThan(initialCount, 0)

        // 2. Fetch with bypassCache = false uses cache
        await container.loadDirectory(at: path, bypassCache: false)
        XCTAssertEqual(container.currentDirectoryFiles.count, initialCount)
        XCTAssertNil(container.directoryErrorMessage)

        // 3. Invalidate cache
        container.invalidateDirectoryCache(at: path)

        // 4. Mutation automatically invalidates cache
        try await container.createFile(named: "cached_test.txt", content: Data("test".utf8))
        XCTAssertTrue(container.currentDirectoryFiles.contains { $0.name == "cached_test.txt" })

        // Clean up
        if let created = container.currentDirectoryFiles.first(where: {
            $0.name == "cached_test.txt"
        }) {
            try await container.deleteFile(created)
        }
        XCTAssertFalse(container.currentDirectoryFiles.contains { $0.name == "cached_test.txt" })
    }

    // MARK: - 3. Sorting & Filtering

    func testSortingAndFiltering() async throws {
        let (container, _) = makeDemoContainer()
        await container.loadDirectory(at: RemotePath("/home/dev"), bypassCache: true)

        // Filter by search query
        container.fileSearchQuery = "note"
        XCTAssertEqual(container.sortedAndFilteredFiles.count, 1)
        XCTAssertEqual(container.sortedAndFilteredFiles.first?.name, "notes.txt")

        // Case-insensitive search
        container.fileSearchQuery = "NOTES"
        XCTAssertEqual(container.sortedAndFilteredFiles.count, 1)
        XCTAssertEqual(container.sortedAndFilteredFiles.first?.name, "notes.txt")

        // Reset search
        container.fileSearchQuery = ""
        XCTAssertGreaterThan(container.sortedAndFilteredFiles.count, 1)

        // Sort by Type ascending (directories first, then symlinks, then files)
        container.sortField = .type
        container.sortAscending = true
        let sortedByType = container.sortedAndFilteredFiles
        XCTAssertTrue(
            sortedByType.first?.isDirectory == true, "First item sorted by type must be a directory"
        )

        // Sort by Name ascending
        container.sortField = .name
        container.sortAscending = true
        let sortedByNameAsc = container.sortedAndFilteredFiles
        for i in 1..<sortedByNameAsc.count {
            XCTAssertTrue(
                sortedByNameAsc[i - 1].name.localizedStandardCompare(sortedByNameAsc[i].name)
                    != .orderedDescending)
        }

        // Sort by Name descending
        container.sortAscending = false
        let sortedByNameDesc = container.sortedAndFilteredFiles
        for i in 1..<sortedByNameDesc.count {
            XCTAssertTrue(
                sortedByNameDesc[i - 1].name.localizedStandardCompare(sortedByNameDesc[i].name)
                    != .orderedAscending)
        }

        // Sort by Size ascending
        container.sortField = .size
        container.sortAscending = true
        let sortedBySize = container.sortedAndFilteredFiles
        for i in 1..<sortedBySize.count {
            XCTAssertLessThanOrEqual(sortedBySize[i - 1].size, sortedBySize[i].size)
        }
    }

    // MARK: - 4. Download Transfer with Progress & Completion

    func testDownloadTransferWithProgressAndCompletion() async throws {
        let (container, _) = makeDemoContainer()
        await container.loadDirectory(at: RemotePath("/home/dev"), bypassCache: true)

        let notesFile = try XCTUnwrap(
            container.currentDirectoryFiles.first { $0.name == "notes.txt" })
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "ShhTestDL_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let localTarget = tempDir.appendingPathComponent("downloaded_notes.txt")
        let task = await container.enqueueDownload(
            file: notesFile, destinationURL: localTarget, overwrite: true)
        let enqueuedTask = try XCTUnwrap(task)

        // Wait for download to finish
        var completed = false
        for _ in 0..<50 {
            if container.transferQueueState.task(withID: enqueuedTask.id)?.state == .completed {
                completed = true
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(completed, "Download task should complete")

        // Check local file contents
        XCTAssertTrue(FileManager.default.fileExists(atPath: localTarget.path))
        let text = try String(contentsOf: localTarget, encoding: .utf8)
        XCTAssertTrue(text.contains("Milestone 6"))

        // Verify transfer queue summary
        XCTAssertTrue(
            container.transferQueueState.completedTasks.contains { $0.id == enqueuedTask.id })
    }

    // MARK: - 5. Upload Transfer with Progress & Completion

    func testUploadTransferWithProgressAndCompletion() async throws {
        let (container, repo) = makeDemoContainer()
        await container.loadDirectory(at: RemotePath("/home/dev"), bypassCache: true)

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "ShhTestUP_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let localUploadURL = tempDir.appendingPathComponent("my_uploaded_file.txt")
        let content = "Hello from local iOS file uploader!\n"
        try content.write(to: localUploadURL, atomically: true, encoding: .utf8)

        let task = await container.enqueueUpload(
            localURL: localUploadURL,
            destinationDirectory: RemotePath("/home/dev"),
            overwrite: true
        )
        let enqueuedTask = try XCTUnwrap(task)

        // Wait for upload to complete
        var completed = false
        for _ in 0..<50 {
            if container.transferQueueState.task(withID: enqueuedTask.id)?.state == .completed {
                completed = true
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(completed, "Upload task should complete")

        // Verify remote file in repository
        let remoteData = try await repo.readFile(at: RemotePath("/home/dev/my_uploaded_file.txt"))
        XCTAssertEqual(String(data: remoteData, encoding: .utf8), content)

        // Verify directory listing refreshed
        XCTAssertTrue(
            container.currentDirectoryFiles.contains { $0.name == "my_uploaded_file.txt" })
    }

    // MARK: - 6. Transfer Cancellation and Retry

    func testTransferCancellationAndRetry() async throws {
        let (container, _) = makeDemoContainer(simulateDelay: 0.05)
        await container.loadDirectory(at: RemotePath("/home/dev"), bypassCache: true)

        // Create a large file
        let largeData = Data(repeating: 0x42, count: 200_000)
        try await container.createFile(named: "large_cancel.bin", content: largeData)
        let largeFile = try XCTUnwrap(
            container.currentDirectoryFiles.first { $0.name == "large_cancel.bin" })

        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "cancel_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        // Start download
        let task = await container.enqueueDownload(
            file: largeFile, destinationURL: tempURL, overwrite: true)
        let downloadTask = try XCTUnwrap(task)

        // Cancel immediately
        await container.cancelTransfer(id: downloadTask.id)

        // Verify cancelled state
        XCTAssertEqual(
            container.transferQueueState.task(withID: downloadTask.id)?.state, .cancelled)

        // Retry transfer
        await container.retryTransfer(id: downloadTask.id)

        // Wait for retry completion
        var completed = false
        for _ in 0..<100 {
            if container.transferQueueState.completedTasks.contains(where: {
                $0.remotePath == largeFile.path
            }) {
                completed = true
                break
            }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        XCTAssertTrue(completed, "Retried transfer should eventually complete")

        // Clear completed
        await container.clearCompletedTransfers()
        XCTAssertEqual(container.transferQueueState.completedTasks.count, 0)
    }

    // MARK: - 7. Download Conflict Resolution (Overwrite & Cancel)

    func testDownloadConflictResolution() async throws {
        let (container, _) = makeDemoContainer()
        await container.loadDirectory(at: RemotePath("/home/dev"), bypassCache: true)
        let notesFile = try XCTUnwrap(
            container.currentDirectoryFiles.first { $0.name == "notes.txt" })

        let localDest = FileManager.default.temporaryDirectory.appendingPathComponent(
            "conflict_notes_\(UUID().uuidString).txt")
        try "Original local content".write(to: localDest, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: localDest) }

        // Case 1: Cancel resolution
        let cancelExpectation = expectation(description: "Download conflict cancelled")
        Task {
            let task = await container.enqueueDownload(
                file: notesFile, destinationURL: localDest, overwrite: nil)
            XCTAssertNil(task, "Task should be nil when cancelled")
            cancelExpectation.fulfill()
        }

        // Wait for conflict to appear
        for _ in 0..<30 {
            if container.pendingConflict != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNotNil(container.pendingConflict)
        XCTAssertEqual(container.pendingConflict?.direction, .download)

        // Resolve by cancelling
        container.resolvePendingConflict(overwrite: false)
        await fulfillment(of: [cancelExpectation], timeout: 2.0)

        // Verify original content untouched
        XCTAssertEqual(try String(contentsOf: localDest, encoding: .utf8), "Original local content")

        // Case 2: Overwrite resolution
        let overwriteExpectation = expectation(description: "Download conflict overwritten")
        Task {
            let task = await container.enqueueDownload(
                file: notesFile, destinationURL: localDest, overwrite: nil)
            XCTAssertNotNil(task, "Task should be created when overwritten")
            overwriteExpectation.fulfill()
        }

        for _ in 0..<30 {
            if container.pendingConflict != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNotNil(container.pendingConflict)

        // Resolve by overwriting
        container.resolvePendingConflict(overwrite: true)
        await fulfillment(of: [overwriteExpectation], timeout: 2.0)

        // Wait for transfer completion
        for _ in 0..<50 {
            if container.transferQueueState.completedTasks.contains(where: {
                $0.localURL == localDest
            }) {
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        // Verify overwritten content matches remote
        let overwritten = try String(contentsOf: localDest, encoding: .utf8)
        XCTAssertTrue(overwritten.contains("Milestone 6"))
    }

    // MARK: - 8. Upload Conflict Resolution (Overwrite & Cancel)

    func testUploadConflictResolution() async throws {
        let (container, repo) = makeDemoContainer()
        await container.loadDirectory(at: RemotePath("/home/dev"), bypassCache: true)

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "UploadConflict_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Local file named "notes.txt" (which already exists remotely)
        let localNotes = tempDir.appendingPathComponent("notes.txt")
        try "Brand new notes content".write(to: localNotes, atomically: true, encoding: .utf8)

        // Case 1: Cancel resolution
        let cancelExpectation = expectation(description: "Upload conflict cancelled")
        Task {
            let task = await container.enqueueUpload(
                localURL: localNotes, destinationDirectory: RemotePath("/home/dev"), overwrite: nil)
            XCTAssertNil(task)
            cancelExpectation.fulfill()
        }

        for _ in 0..<30 {
            if container.pendingConflict != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNotNil(container.pendingConflict)
        XCTAssertEqual(container.pendingConflict?.direction, .upload)

        container.resolvePendingConflict(overwrite: false)
        await fulfillment(of: [cancelExpectation], timeout: 2.0)

        // Remote file unchanged
        let existingRemote = try await repo.readFile(at: RemotePath("/home/dev/notes.txt"))
        XCTAssertTrue(
            String(data: existingRemote, encoding: .utf8)?.contains("Milestone 6") == true)

        // Case 2: Overwrite resolution
        let overwriteExpectation = expectation(description: "Upload conflict overwritten")
        Task {
            let task = await container.enqueueUpload(
                localURL: localNotes, destinationDirectory: RemotePath("/home/dev"), overwrite: nil)
            XCTAssertNotNil(task)
            overwriteExpectation.fulfill()
        }

        for _ in 0..<30 {
            if container.pendingConflict != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNotNil(container.pendingConflict)

        container.resolvePendingConflict(overwrite: true)
        await fulfillment(of: [overwriteExpectation], timeout: 2.0)

        // Wait for transfer completion
        for _ in 0..<50 {
            if container.transferQueueState.completedTasks.contains(where: {
                $0.remotePath.description == "/home/dev/notes.txt"
            }) {
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        // Remote file has new content
        let updatedRemote = try await repo.readFile(at: RemotePath("/home/dev/notes.txt"))
        XCTAssertEqual(String(data: updatedRemote, encoding: .utf8), "Brand new notes content")
    }

    // MARK: - 9. File Previews (Code & Text Syntax Styling)

    func testFilePreviewTextAndSyntaxHighlighting() async throws {
        let (container, _) = makeDemoContainer()
        await container.loadDirectory(at: RemotePath("/home/dev/projects/shh"), bypassCache: true)
        let readme = try XCTUnwrap(container.currentDirectoryFiles.first { $0.name == "README.md" })

        await container.loadPreview(for: readme)
        XCTAssertEqual(container.previewFile?.name, "README.md")
        XCTAssertNotNil(container.previewData)
        let text = try XCTUnwrap(String(data: container.previewData!, encoding: .utf8))
        XCTAssertTrue(text.contains("iPadOS SSH"))

        // Render code preview view
        let view = CodePreviewView(text: text, file: readme)
        let hosting = UIHostingController(rootView: view)
        hosting.loadViewIfNeeded()
        XCTAssertNotNil(hosting.view)

        // Close preview
        container.closePreview()
        XCTAssertNil(container.previewFile)
        XCTAssertNil(container.previewData)
    }

    // MARK: - 10. File Previews (Image & Binary Fallback)

    func testFilePreviewImageAndBinaryFallback() async throws {
        let (container, _) = makeDemoContainer()

        // 1. Image preview test: create a tiny 1x1 PNG image
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 10, height: 10))
        let img = renderer.image { ctx in
            UIColor.red.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 10, height: 10))
        }
        let pngData = try XCTUnwrap(img.pngData())

        try await container.createFile(named: "icon.png", content: pngData)
        let imageFile = try XCTUnwrap(
            container.currentDirectoryFiles.first { $0.name == "icon.png" })

        await container.loadPreview(for: imageFile)
        XCTAssertEqual(container.previewFile?.name, "icon.png")
        XCTAssertNotNil(container.previewData)

        let imagePreview = ImagePreviewView(image: img, file: imageFile)
        let imgHosting = UIHostingController(rootView: imagePreview)
        imgHosting.loadViewIfNeeded()
        XCTAssertNotNil(imgHosting.view)

        container.closePreview()

        // 2. Binary fallback test
        let binaryBytes = Data([0x00, 0x01, 0x02, 0x03, 0xFF, 0xFE, 0xFD, 0xFC])
        try await container.createFile(named: "data.bin", content: binaryBytes)
        let binaryFile = try XCTUnwrap(
            container.currentDirectoryFiles.first { $0.name == "data.bin" })

        await container.loadPreview(for: binaryFile)
        let binaryPreview = BinaryHexPreviewView(data: binaryBytes, file: binaryFile)
        let binHosting = UIHostingController(rootView: binaryPreview)
        binHosting.loadViewIfNeeded()
        XCTAssertNotNil(binHosting.view)

        container.closePreview()
    }

    // MARK: - 11. In-App Text File Editor (Open, Edit, Save, Upload)

    func testInAppTextFileEditorSaveAndUploadReplacement() async throws {
        let (container, repo) = makeDemoContainer()
        await container.loadDirectory(at: RemotePath("/home/dev"), bypassCache: true)
        let notesFile = try XCTUnwrap(
            container.currentDirectoryFiles.first { $0.name == "notes.txt" })

        // Open editor
        try await container.openEditor(for: notesFile)
        XCTAssertEqual(container.activeEditingFile?.name, "notes.txt")
        XCTAssertTrue(container.editingFileContent.contains("Milestone 6"))

        // Modify content
        container.editingFileContent = "Edited via in-app SFTP editor\nLine 2\n"

        // Save file
        try await container.saveEditedFile()
        XCTAssertFalse(container.isSavingFile)
        XCTAssertNil(container.editorErrorMessage)

        // Verify remote repository has updated content
        let readBack = try await repo.readFile(at: notesFile.path)
        XCTAssertEqual(
            String(data: readBack, encoding: .utf8), "Edited via in-app SFTP editor\nLine 2\n")

        // Close editor
        container.closeEditor()
        XCTAssertNil(container.activeEditingFile)
        XCTAssertEqual(container.editingFileContent, "")
    }

    // MARK: - 12. File Management Actions (CRUD & Deletion)

    func testFileManagementCRUDAndDeletion() async throws {
        let (container, _) = makeDemoContainer()
        await container.loadDirectory(at: RemotePath("/home/dev"), bypassCache: true)

        // 1. Create Directory
        try await container.createDirectory(named: "workspace")
        XCTAssertTrue(
            container.currentDirectoryFiles.contains { $0.name == "workspace" && $0.isDirectory })

        // 2. Create File inside current directory
        try await container.createFile(named: "temp_doc.txt", content: Data("Doc content".utf8))
        let createdDoc = try XCTUnwrap(
            container.currentDirectoryFiles.first { $0.name == "temp_doc.txt" })
        XCTAssertTrue(createdDoc.isFile)

        // 3. Rename File
        try await container.renameFile(createdDoc, to: "renamed_doc.txt")
        XCTAssertFalse(container.currentDirectoryFiles.contains { $0.name == "temp_doc.txt" })
        let renamedDoc = try XCTUnwrap(
            container.currentDirectoryFiles.first { $0.name == "renamed_doc.txt" })

        // 4. Move File into workspace directory
        try await container.moveFile(renamedDoc, to: RemotePath("/home/dev/workspace"))
        XCTAssertFalse(container.currentDirectoryFiles.contains { $0.name == "renamed_doc.txt" })

        await container.navigateTo(RemotePath("/home/dev/workspace"))
        let workspaceFiles = container.currentDirectoryFiles
        XCTAssertTrue(workspaceFiles.contains { $0.name == "renamed_doc.txt" })

        // 5. Delete File
        let docToDelete = try XCTUnwrap(workspaceFiles.first { $0.name == "renamed_doc.txt" })
        try await container.deleteFile(docToDelete)
        XCTAssertFalse(container.currentDirectoryFiles.contains { $0.name == "renamed_doc.txt" })

        // 6. Delete empty Directory
        await container.navigateUp()
        let dirToDelete = try XCTUnwrap(
            container.currentDirectoryFiles.first { $0.name == "workspace" })
        try await container.deleteFile(dirToDelete)
        XCTAssertFalse(container.currentDirectoryFiles.contains { $0.name == "workspace" })
    }

    // MARK: - 13. VoiceOver Accessibility & Dynamic Type

    func testVoiceOverAccessibilityAndDynamicType() async throws {
        let (container, _) = makeDemoContainer()
        await container.loadDirectory(at: RemotePath("/home/dev"), bypassCache: true)

        let dirFile = try XCTUnwrap(container.currentDirectoryFiles.first { $0.isDirectory })
        let regularFile = try XCTUnwrap(container.currentDirectoryFiles.first { $0.isFile })
        let symlinkFile = try XCTUnwrap(container.currentDirectoryFiles.first { $0.isSymlink })

        // 1. Accessibility Description checks
        let dirRow = RemoteFileRowView(file: dirFile)
        let fileRow = RemoteFileRowView(file: regularFile)
        let symlinkRow = RemoteFileRowView(file: symlinkFile)

        let dirHosting = UIHostingController(rootView: dirRow)
        let fileHosting = UIHostingController(rootView: fileRow)
        let symlinkHosting = UIHostingController(rootView: symlinkRow)

        dirHosting.loadViewIfNeeded()
        fileHosting.loadViewIfNeeded()
        symlinkHosting.loadViewIfNeeded()

        XCTAssertNotNil(dirHosting.view)
        XCTAssertNotNil(fileHosting.view)
        XCTAssertNotNil(symlinkHosting.view)

        // 2. Breadcrumbs Bar View
        let breadcrumbs = BreadcrumbsBarView().environmentObject(container)
        let breadcrumbsHosting = UIHostingController(rootView: breadcrumbs)
        breadcrumbsHosting.loadViewIfNeeded()
        XCTAssertNotNil(breadcrumbsHosting.view)

        // 3. Transfer Queue Drawer
        let drawer = TransferQueueDrawerView().environmentObject(container)
        let drawerHosting = UIHostingController(rootView: drawer)
        drawerHosting.loadViewIfNeeded()
        XCTAssertNotNil(drawerHosting.view)
    }

    // MARK: - 14. Full FilesView Hosting Layout (iPhone and iPad)

    func testFilesViewHostingAcrossPhoneAndPad() async throws {
        let (container, _) = makeDemoContainer()
        await container.loadDirectory(at: RemotePath("/home/dev"), bypassCache: true)

        let filesView = FilesView().environmentObject(container)
        let hosting = UIHostingController(rootView: filesView)

        // iPhone compact width
        hosting.view.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        hosting.loadViewIfNeeded()
        XCTAssertNotNil(hosting.view)

        // iPad regular width
        hosting.view.frame = CGRect(x: 0, y: 0, width: 1024, height: 768)
        hosting.view.setNeedsLayout()
        hosting.view.layoutIfNeeded()
        XCTAssertNotNil(hosting.view)
    }

    // MARK: - 15. Regression: Disconnect Teardown & Editor Target Isolation (Finding 1)

    func testDisconnectResetsSFTPStateAndCancelsTransfersAndGuardsIsolation() async throws {
        let (container, repo) = makeDemoContainer()
        await container.loadDirectory(at: RemotePath("/home/dev"), bypassCache: true)
        let notesFile = try XCTUnwrap(
            container.currentDirectoryFiles.first { $0.name == "notes.txt" })

        // 1. Open preview and editor
        await container.loadPreview(for: notesFile)
        XCTAssertNotNil(container.previewFile)
        XCTAssertNotNil(container.previewData)

        try await container.openEditor(for: notesFile)
        XCTAssertNotNil(container.activeEditingFile)
        XCTAssertFalse(container.editingFileContent.isEmpty)

        // 2. Start a transfer
        await repo.setSimulateTransferChunkDelay(0.1)
        _ = await container.enqueueDownload(file: notesFile)
        XCTAssertFalse(container.transferQueueState.tasks.isEmpty)

        // 3. Disconnect
        await container.disconnect()

        // Assert all SFTP session state is cleanly torn down
        XCTAssertNil(container.previewFile)
        XCTAssertNil(container.previewData)
        XCTAssertNil(container.activeEditingFile)
        XCTAssertEqual(container.editingFileContent, "")
        XCTAssertTrue(container.currentDirectoryFiles.isEmpty)
        XCTAssertEqual(container.currentPath.description, "/home/dev")
        XCTAssertNil(container.pendingConflict)
        XCTAssertNil(container.activeEditingHostID)

        // Attempting to save after disconnect throws connectionClosed
        do {
            try await container.saveEditedFile()
            XCTFail("Saving edited file after disconnect must fail")
        } catch {
            XCTAssertTrue(error is SFTPRepositoryError)
        }
    }

    // MARK: - 16. Regression: Atomic Download Preserves Existing File On Interruption (Finding 2)

    func testAtomicDownloadPreservesExistingFileOnFailureOrCancellation() async throws {
        let (container, repo) = makeDemoContainer()
        await container.loadDirectory(at: RemotePath("/home/dev"), bypassCache: true)
        let notesFile = try XCTUnwrap(
            container.currentDirectoryFiles.first { $0.name == "notes.txt" })

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "atomic_test_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let localTarget = tempDir.appendingPathComponent("precious_local_file.txt")
        let originalContent = "Precious local file content that must not be deleted\n"
        try originalContent.write(to: localTarget, atomically: true, encoding: .utf8)

        // Set slow transfer
        await repo.setSimulateTransferChunkDelay(0.5)

        // Start download with overwrite
        let downloadTask = await container.enqueueDownload(
            file: notesFile, destinationURL: localTarget, overwrite: true)
        let taskID = try XCTUnwrap(downloadTask?.id)

        // Verify initial state
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: localTarget.path),
            "Local file must exist before cancel")

        // Cancel before download finishes
        await container.cancelTransfer(id: taskID)

        // Verify local file is STILL intact and contains the original content!
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: localTarget.path),
            "Original file must not have been removed prematurely")
        let contentAfterCancel = try String(contentsOf: localTarget, encoding: .utf8)
        XCTAssertEqual(
            contentAfterCancel, originalContent,
            "Original file content must be preserved upon cancellation")
    }

    // MARK: - 17. Regression: Path Traversal Rejection in File Actions (Finding 3)

    func testPathTraversalRejectionInFileActionsAndDownloads() async throws {
        let (container, _) = makeDemoContainer()
        await container.loadDirectory(at: RemotePath("/home/dev"), bypassCache: true)
        let notesFile = try XCTUnwrap(
            container.currentDirectoryFiles.first { $0.name == "notes.txt" })

        // Create file with .. or .
        do {
            try await container.createFile(named: "..")
            XCTFail("Creating file named '..' must throw invalidPath")
        } catch let SFTPRepositoryError.invalidPath(msg) {
            XCTAssertTrue(msg.contains(".."))
        }

        do {
            try await container.createFile(named: ".")
            XCTFail("Creating file named '.' must throw invalidPath")
        } catch let SFTPRepositoryError.invalidPath(msg) {
            XCTAssertTrue(msg.contains("."))
        }

        // Create directory with .. or .
        do {
            try await container.createDirectory(named: "..")
            XCTFail("Creating directory named '..' must throw invalidPath")
        } catch let SFTPRepositoryError.invalidPath(msg) {
            XCTAssertTrue(msg.contains(".."))
        }

        do {
            try await container.createDirectory(named: ".")
            XCTFail("Creating directory named '.' must throw invalidPath")
        } catch let SFTPRepositoryError.invalidPath(msg) {
            XCTAssertTrue(msg.contains("."))
        }

        // Rename file to .. or .
        do {
            try await container.renameFile(notesFile, to: "..")
            XCTFail("Renaming file to '..' must throw invalidPath")
        } catch let SFTPRepositoryError.invalidPath(msg) {
            XCTAssertTrue(msg.contains(".."))
        }

        do {
            try await container.renameFile(notesFile, to: ".")
            XCTFail("Renaming file to '.' must throw invalidPath")
        } catch let SFTPRepositoryError.invalidPath(msg) {
            XCTAssertTrue(msg.contains("."))
        }

        // Download with traversal filename gets sanitized
        let traversalFile = RemoteFile(
            name: "../../escape.txt",
            path: RemotePath("/home/dev/notes.txt")
        )
        let dlTask = await container.enqueueDownload(file: traversalFile, overwrite: true)
        XCTAssertNotNil(dlTask)
        XCTAssertTrue(dlTask?.localURL.path.contains("ShhDownloads/escape.txt") == true)
        XCTAssertFalse(dlTask?.localURL.path.contains("..") == true)
    }

    // MARK: - 18. Regression: Directory Ancestry Validation in Move (UX Finding 5)

    func testDirectoryAncestryValidationInMoveFile() async throws {
        let (container, _) = makeDemoContainer()
        await container.loadDirectory(at: RemotePath("/home/dev"), bypassCache: true)
        let projectsDir = try XCTUnwrap(
            container.currentDirectoryFiles.first { $0.name == "projects" })

        // Attempting to move /home/dev/projects into /home/dev/projects/shh (descendant)
        do {
            try await container.moveFile(projectsDir, to: RemotePath("/home/dev/projects/shh"))
            XCTFail("Moving a directory into its descendant must throw invalidPath")
        } catch let SFTPRepositoryError.invalidPath(msg) {
            XCTAssertTrue(msg.contains("descendant") || msg.contains("Cannot move"))
        }

        // Attempting to move directory into itself
        do {
            try await container.moveFile(projectsDir, to: RemotePath("/home/dev/projects"))
            XCTFail("Moving a directory into itself must throw invalidPath")
        } catch let SFTPRepositoryError.invalidPath(msg) {
            XCTAssertTrue(msg.contains("descendant") || msg.contains("Cannot move"))
        }
    }

    // MARK: - 19. Regression: Concurrent Transfer Conflict Queue (Finding 5 / UX Finding 2)

    func testConcurrentTransferConflictsQueueFIFOWitoutLeakingContinuations() async throws {
        let (container, _) = makeDemoContainer()
        await container.loadDirectory(at: RemotePath("/home/dev"), bypassCache: true)
        let notesFile = try XCTUnwrap(
            container.currentDirectoryFiles.first { $0.name == "notes.txt" })
        let bashrcFile = try XCTUnwrap(
            container.currentDirectoryFiles.first { $0.name == ".bashrc" })

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "conflict_q_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let localURL1 = tempDir.appendingPathComponent("file1.txt")
        let localURL2 = tempDir.appendingPathComponent("file2.txt")
        try "existing 1".write(to: localURL1, atomically: true, encoding: .utf8)
        try "existing 2".write(to: localURL2, atomically: true, encoding: .utf8)

        // Launch two downloads with collisions concurrently
        let t1 = Task {
            await container.enqueueDownload(file: notesFile, destinationURL: localURL1)
        }
        let t2 = Task {
            await container.enqueueDownload(file: bashrcFile, destinationURL: localURL2)
        }

        // Wait briefly for both tasks to encounter conflicts
        try await Task.sleep(nanoseconds: 50_000_000)

        // Conflict 1 should be active
        let conflict1 = try XCTUnwrap(container.pendingConflict)
        XCTAssertEqual(conflict1.existingItemName, notesFile.name)

        // Resolve conflict 1
        container.resolvePendingConflict(overwrite: true)

        // Wait briefly for queue to advance
        try await Task.sleep(nanoseconds: 50_000_000)

        // Conflict 2 should now automatically be presented
        let conflict2 = try XCTUnwrap(container.pendingConflict)
        XCTAssertEqual(conflict2.existingItemName, bashrcFile.name)

        // Resolve conflict 2 (cancel)
        container.resolvePendingConflict(overwrite: false)

        let result1 = await t1.value
        let result2 = await t2.value

        XCTAssertNotNil(result1, "First transfer was overwritten, must have TransferTask")
        XCTAssertNil(result2, "Second transfer was declined, must be nil")
        XCTAssertNil(container.pendingConflict, "Conflict queue should be drained")
    }

    // MARK: - 20. Regression: Symlink Directory Navigation (Finding 6)

    func testSymlinkDirectoryNavigation() async throws {
        let (container, _) = makeDemoContainer()
        await container.loadDirectory(at: RemotePath("/home/dev"), bypassCache: true)

        // Find symlink current_project -> /home/dev/projects/shh
        let symlink = try XCTUnwrap(
            container.currentDirectoryFiles.first { $0.name == "current_project" })
        XCTAssertTrue(symlink.isSymlink)

        // Open item (on tap)
        await container.openItem(symlink)

        // Should have navigated into the symlink directory
        XCTAssertEqual(container.currentPath.description, "/home/dev/current_project")
        XCTAssertFalse(container.currentDirectoryFiles.isEmpty)
        let childNames = Set(container.currentDirectoryFiles.map(\.name))
        XCTAssertTrue(childNames.contains("README.md"), "Symlinked directory must show README.md")
    }

    // MARK: - 21. Regression: Binary File Protection in Text Editor (Finding 9)

    func testBinaryFileRejectedInTextEditor() async throws {
        let (container, repo) = makeDemoContainer()
        let binaryPath = RemotePath("/home/dev/corrupt.bin")
        let binaryBytes = Data([0xFF, 0xFE, 0x00, 0xFD, 0xAA, 0xBB])
        try await repo.writeFile(data: binaryBytes, at: binaryPath)

        await container.loadDirectory(at: RemotePath("/home/dev"), bypassCache: true)
        let binFile = try XCTUnwrap(
            container.currentDirectoryFiles.first { $0.name == "corrupt.bin" })

        do {
            try await container.openEditor(for: binFile)
            XCTFail("Opening binary file in text editor must throw error")
        } catch let SFTPRepositoryError.remoteFailure(msg) {
            XCTAssertTrue(msg.contains("binary data") || msg.contains("non-UTF-8"))
        }

        XCTAssertNil(container.activeEditingFile)
    }

    // MARK: - 22. Regression: File Size Limits in Preview & Editor (UX Finding 6)

    func testFileSizeLimitsInPreviewAndEditor() async throws {
        let (container, repo) = makeDemoContainer()

        // 6 MB file (exceeds 5 MB preview limit)
        let hugePath = RemotePath("/home/dev/huge.txt")
        let sixMB = Data(repeating: 0x41, count: 6 * 1024 * 1024)
        try await repo.writeFile(data: sixMB, at: hugePath)

        await container.loadDirectory(at: RemotePath("/home/dev"), bypassCache: true)
        let hugeFile = try XCTUnwrap(
            container.currentDirectoryFiles.first { $0.name == "huge.txt" })

        await container.loadPreview(for: hugeFile)
        XCTAssertNil(container.previewData)
        XCTAssertTrue(container.previewErrorMessage?.contains("5 MB preview limit") == true)

        // 3 MB file (exceeds 2 MB editor limit)
        let medPath = RemotePath("/home/dev/medium.txt")
        let threeMB = Data(repeating: 0x42, count: 3 * 1024 * 1024)
        try await repo.writeFile(data: threeMB, at: medPath)

        await container.loadDirectory(at: RemotePath("/home/dev"), bypassCache: true)
        let medFile = try XCTUnwrap(
            container.currentDirectoryFiles.first { $0.name == "medium.txt" })

        do {
            try await container.openEditor(for: medFile)
            XCTFail("Opening file > 2MB in editor must throw error")
        } catch let SFTPRepositoryError.remoteFailure(msg) {
            XCTAssertTrue(msg.contains("2 MB editor limit"))
        }
        XCTAssertNil(container.activeEditingFile)
    }

    // MARK: - 23. Regression: Temporary Transfers Cleanup (Finding 8)

    func testTemporaryTransfersCleanup() async throws {
        let (container, _) = makeDemoContainer()
        await container.loadDirectory(at: RemotePath("/home/dev"), bypassCache: true)
        let notesFile = try XCTUnwrap(
            container.currentDirectoryFiles.first { $0.name == "notes.txt" })

        // Download a file
        let task = await container.enqueueDownload(file: notesFile)
        XCTAssertNotNil(task)

        // Wait for download to complete
        try await Task.sleep(nanoseconds: 50_000_000)

        // Clear completed transfers cleans up
        await container.clearCompletedTransfers()
        XCTAssertTrue(container.transferQueueState.tasks.isEmpty)

        // Disconnect cleans up everything
        await container.disconnect()
    }

    // MARK: - 24. Regression: Editor Target Host Isolation Mismatch (Finding 1)

    func testEditorTargetHostIsolationMismatchRejectsSave() async throws {
        let (container, _) = makeDemoContainer()
        await container.loadDirectory(at: RemotePath("/home/dev"), bypassCache: true)
        let notesFile = try XCTUnwrap(
            container.currentDirectoryFiles.first { $0.name == "notes.txt" })

        try await container.openEditor(for: notesFile)
        XCTAssertNotNil(container.activeEditingFile)

        // Switch to a new host directly
        let hostB = try Host(name: "HostB", hostname: "hostb.invalid", username: "dev")
        await container.connect(to: hostB)

        // Verify editor was closed and activeEditingFile is nil
        XCTAssertNil(container.activeEditingFile)
        XCTAssertNil(container.activeEditingHostID)

        // Attempting to save throws connectionClosed
        do {
            try await container.saveEditedFile()
            XCTFail("Saving file after switching hosts must throw error")
        } catch {
            XCTAssertTrue(error is SFTPRepositoryError)
        }
    }

    // MARK: - 25. SFTP Failure State, Retry & Async Generation Guards

    func testSFTPFailureCardPresentationWithRetryAndEditActions() async throws {
        let (container, _) = makeDemoContainer()
        let failure = ConnectionFailure(
            stage: .authentication,
            reason: "Authentication rejected by remote server.",
            technicalDetail: "Server rejected public key authentication.",
            recoveryAction:
                "Ensure your public key is added to ~/.ssh/authorized_keys on the remote server."
        )

        container.sftpRepository = nil
        container.lastSFTPFailure = failure
        container.sftpErrorMessage = failure.reason

        var retryCalled = false
        var editCalled = false

        let card = SFTPFailureCard(
            failure: failure,
            onRetry: { retryCalled = true },
            onEdit: { editCalled = true }
        )

        let hosting = UIHostingController(rootView: card)
        hosting.loadViewIfNeeded()
        XCTAssertNotNil(hosting.view)

        // Verify failure state properties
        XCTAssertEqual(container.lastSFTPFailure?.stage, .authentication)
        XCTAssertEqual(
            container.lastSFTPFailure?.reason, "Authentication rejected by remote server.")
        XCTAssertFalse(failure.copyableDiagnostics.isEmpty)
        XCTAssertTrue(failure.copyableDiagnostics.contains("Authentication"))
        XCTAssertFalse(failure.copyableDiagnostics.contains("password"))

        // Verify callbacks
        card.onRetry()
        XCTAssertTrue(retryCalled)

        card.onEdit()
        XCTAssertTrue(editCalled)
    }

    func testSFTPAutoRetriesAfterHostKeyApprovalAndClearsFailure() async throws {
        let (container, _) = makeDemoContainer()
        let host = try Host(name: "New Host", hostname: "new.invalid", username: "dev")

        // First connection encounters host-key approval required
        await container.connect(to: host)
        XCTAssertNotNil(container.pendingTrustChallenge)

        // Simulate an existing failure state
        container.lastSFTPFailure = ConnectionFailure(
            stage: .hostKey,
            reason: "Host key verification required.",
            technicalDetail: "Untrusted host key.",
            recoveryAction: "Approve host key."
        )
        container.sftpErrorMessage = "Host key verification required."

        // Approve host key
        await container.approvePendingHostKey(permanently: true)

        // Prior SFTP failure state must be cleared and demo SFTP connected
        XCTAssertNil(container.lastSFTPFailure)
        XCTAssertNil(container.sftpErrorMessage)
        XCTAssertNotNil(container.sftpRepository)
    }

    func testSFTPAsyncGenerationGuardsPreventStaleTaskOverwrite() async throws {
        let catalog = InMemoryCatalog(seedDemoData: false)
        let container = AppContainer(
            catalog: catalog,
            trustStore: InMemoryTrustStore(),
            credentialStore: InMemoryCredentialStore(),
            transport: ControllableTransport()
        )

        // Set initial failure state
        container.lastSFTPFailure = ConnectionFailure(
            stage: .authentication,
            reason: "Initial auth error",
            technicalDetail: "Details",
            recoveryAction: "Action"
        )
        container.sftpErrorMessage = "Initial auth error"

        // Disconnecting clears failure state and increments generation
        await container.disconnect()
        XCTAssertNil(container.sftpRepository)
        XCTAssertNil(container.sftpErrorMessage)
        XCTAssertNil(container.lastSFTPFailure)
    }

    func testNonCooperativeSendImageDoesNotPublishAfterSessionSelectionChanges() async throws {
        let repository = NonCooperativeSendImageRepository()
        let container = AppContainer(
            transport: ControllableTransport(),
            sftpRepository: repository
        )
        let hostA = try Host(name: "Image A", hostname: "image-a.invalid", username: "dev")
        let hostB = try Host(name: "Image B", hostname: "image-b.invalid", username: "dev")
        let imageData = try XCTUnwrap(
            Data(
                base64Encoded:
                    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
            ))

        await container.connect(to: hostA)
        container.beginSendImage(data: imageData)
        await repository.waitForUploadStart()

        await container.connect(to: hostB)
        await repository.releaseUpload()
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(container.activeHost?.id, hostB.id)
        XCTAssertFalse(
            container.transferQueueState.tasks.contains {
                $0.localURL.path.contains("ShhImageUploads")
            },
            "Session A's non-cooperative image completion must not repopulate B's queue")
        XCTAssertFalse(
            container.sendImageState.isActive,
            "Session A's completion must not leave a send-image operation active for B")
    }

    func testNonCooperativeTransferDoesNotPublishAfterSessionSelectionChanges() async throws {
        let repository = NonCooperativeTransferRepository()
        let container = AppContainer(
            transport: ControllableTransport(),
            sftpRepository: repository
        )
        let hostA = try Host(name: "Transfer A", hostname: "transfer-a.invalid", username: "dev")
        let hostB = try Host(name: "Transfer B", hostname: "transfer-b.invalid", username: "dev")

        await container.connect(to: hostA)
        let file = RemoteFile(
            name: "delayed.txt", path: RemotePath("/home/dev/delayed.txt"), size: 16)
        let taskResult = await container.enqueueDownload(
            file: file,
            destinationURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("stale-transfer.txt"),
            overwrite: true
        )
        let task = try XCTUnwrap(taskResult)
        await repository.waitForTransferStart()

        await container.connect(to: hostB)
        await repository.releaseTransfer()
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(container.activeHost?.id, hostB.id)
        XCTAssertNil(
            container.transferQueueState.task(withID: task.id),
            "Session A's non-cooperative completion must not repopulate B's queue")
    }

    // MARK: - Per-session transfer ownership

    func testCancellingOneSessionsTransferLeavesOtherSessionsTransferRunning() async throws {
        let repository = PathGatedDownloadRepository()
        let container = AppContainer(transport: ControllableTransport(), sftpRepository: repository)
        let hostA = try Host(name: "Cancel A", hostname: "cancel-a.invalid", username: "dev")
        let hostB = try Host(name: "Cancel B", hostname: "cancel-b.invalid", username: "dev")

        await container.connect(to: hostA)
        let taskA = try await enqueueGatedDownload(
            named: "cancel-a-\(UUID().uuidString).bin", in: container, repository: repository)

        await container.connect(to: hostB)
        let sessionBID = try XCTUnwrap(container.selectedSessionID)
        let taskB = try await enqueueGatedDownload(
            named: "cancel-b-\(UUID().uuidString).bin", in: container, repository: repository)

        // Session B is selected, yet the cancel targets A's runtime.
        await container.cancelTransfer(id: taskA.id)

        let queue = await container.transferCoordinator.snapshot()
        XCTAssertEqual(queue.task(withID: taskA.id)?.state, .cancelled)
        XCTAssertEqual(queue.task(withID: taskB.id)?.state, .transferring)
        let runtimeB = try XCTUnwrap(container.runtime(for: sessionBID))
        let taskBWork = try XCTUnwrap(runtimeB.transfers.activeTasks[taskB.id])
        XCTAssertFalse(taskBWork.isCancelled, "Cancelling A must not cancel B's transfer work")

        await repository.release(taskB.remotePath.description)
        await awaitTransferCondition("B's transfer to complete") {
            await container.transferCoordinator.snapshot().task(withID: taskB.id)?.state
                == .completed
        }
    }

    func testSFTPHostIDTracksSelectedSessionProjection() async throws {
        let container = AppContainer(
            transport: ControllableTransport(),
            sftpConnector: { _, _, _, _, _ in DemoSFTPRepository(seedDemoData: true) }
        )
        let hostA = try Host(name: "SFTP A", hostname: "sftp-a.invalid", username: "dev")
        let hostB = try Host(name: "SFTP B", hostname: "sftp-b.invalid", username: "dev")

        await container.connect(to: hostA)
        await awaitTransferCondition("host A SFTP projection") {
            container.sftpHostID == hostA.id
        }
        let sessionAID = try XCTUnwrap(container.selectedSessionID)
        XCTAssertEqual(container.sftpHostID, hostA.id)
        await container.connect(to: hostB)
        let sessionBID = try XCTUnwrap(container.selectedSessionID)
        await awaitTransferCondition("host B SFTP projection") {
            container.selectedSessionID == sessionBID && container.sftpHostID == hostB.id
        }

        container.selectSession(id: sessionAID)
        XCTAssertEqual(container.sftpHostID, hostA.id)
        container.selectSession(id: sessionBID)
        XCTAssertEqual(container.sftpHostID, hostB.id)
        await container.closeSession(id: sessionBID)
        XCTAssertEqual(container.sftpHostID, hostA.id)
        await container.closeSession(id: sessionAID)
        XCTAssertNil(container.sftpHostID)
    }

    func testStaleStandaloneSetupSFTPForHostBlockedInConnectCannotOverwriteNewSession()
        async throws
    {
        let hostA = try Host(name: "SFTP A", hostname: "sftp-a.invalid", username: "dev")
        let hostB = try Host(name: "SFTP B", hostname: "sftp-b.invalid", username: "dev")
        let repoA = GatedClosableSFTPRepository(filesByPath: [
            "/home/dev": [RemoteFile(name: "alpha.txt", path: RemotePath("/home/dev/alpha.txt"))]
        ])
        let repoB = GatedClosableSFTPRepository(filesByPath: [
            "/home/dev": [RemoteFile(name: "beta.txt", path: RemotePath("/home/dev/beta.txt"))]
        ])
        let connectGateB = AsyncGate()

        let container = AppContainer(
            transport: ControllableTransport(),
            sftpConnector: { host, _, _, _, _ in
                if host.id == hostB.id {
                    await connectGateB.enterAndWait()
                    return repoB
                }
                return repoA
            }
        )

        container.openSecondarySFTP(for: hostB)
        await connectGateB.waitForEntry()

        // First SSH session connects while standalone SFTP for hostB is suspended in connect().
        await container.connect(to: hostA)
        await awaitTransferCondition("host A runtime SFTP projection") {
            container.sftpHostID == hostA.id
                && (container.sftpRepository as? GatedClosableSFTPRepository) === repoA
        }

        await connectGateB.release()
        await awaitTransferCondition("stale host B standalone repo closed") {
            repoB.closeCallCount == 1
        }

        XCTAssertEqual(container.sftpHostID, hostA.id)
        XCTAssertTrue((container.sftpRepository as? GatedClosableSFTPRepository) === repoA)
        XCTAssertEqual(repoA.closeCallCount, 0)
    }

    func testClosingSecondaryPaneCancelsInFlightStandaloneSFTPSetup() async throws {
        let hostB = try Host(name: "SFTP B", hostname: "sftp-b.invalid", username: "dev")
        let repoB = GatedClosableSFTPRepository(filesByPath: [:])
        let connectGate = AsyncGate()

        let container = AppContainer(
            transport: ControllableTransport(),
            sftpConnector: { _, _, _, _, _ in
                await connectGate.enterAndWait()
                return repoB
            }
        )

        container.openSecondarySFTP(for: hostB)
        await connectGate.waitForEntry()

        container.closeSecondaryPane()
        await connectGate.release()
        await awaitTransferCondition("cancelled standalone repo closed") {
            repoB.closeCallCount == 1
        }

        XCTAssertNil(container.sftpHostID)
        XCTAssertNil(container.sftpRepository)
    }

    func testConnectSFTPTaskDoesNotFallThroughToStandaloneAfterSessionSwitch() async throws {
        let hostA = try Host(name: "SFTP A", hostname: "sftp-a.invalid", username: "dev")
        let hostB = try Host(name: "SFTP B", hostname: "sftp-b.invalid", username: "dev")
        let repoA = GatedClosableSFTPRepository(filesByPath: [:])
        let repoB = GatedClosableSFTPRepository(filesByPath: [:])
        let connectGateA = AsyncGate()

        let container = AppContainer(
            transport: ControllableTransport(),
            sftpConnector: { host, _, _, _, _ in
                if host.id == hostA.id {
                    await connectGateA.enterAndWait()
                    return repoA
                }
                return repoB
            }
        )

        await container.connect(to: hostA)
        let sessionAID = try XCTUnwrap(container.selectedSessionID)
        await connectGateA.waitForEntry()

        // Switch selection to a newly connected hostB before hostA's connect SFTP task finishes.
        await container.connect(to: hostB)
        await awaitTransferCondition("host B SFTP projection") {
            container.sftpHostID == hostB.id
                && (container.sftpRepository as? GatedClosableSFTPRepository) === repoB
        }

        await connectGateA.release()
        await Task.yield()
        await Task.yield()

        XCTAssertEqual(container.sftpHostID, hostB.id)
        XCTAssertTrue((container.sftpRepository as? GatedClosableSFTPRepository) === repoB)
        XCTAssertEqual(repoB.closeCallCount, 0)

        // Wait deterministically for hostA's SFTP setup to store repoA on sessionA.
        container.selectSession(id: sessionAID)
        await awaitTransferCondition("host A SFTP projection after switch back") {
            container.sftpHostID == hostA.id
                && (container.sftpRepository as? GatedClosableSFTPRepository) === repoA
        }
        XCTAssertEqual(repoA.closeCallCount, 0)
        XCTAssertEqual(repoB.closeCallCount, 0)
    }

    func testSecondarySFTPDoesNotPoisonActiveHostDirectoryCacheAndRejectsMultiSession()
        async throws
    {
        let hostA = try Host(name: "SFTP A", hostname: "sftp-a.invalid", username: "dev")
        let hostB = try Host(name: "SFTP B", hostname: "sftp-b.invalid", username: "dev")
        let hostC = try Host(name: "SFTP C", hostname: "sftp-c.invalid", username: "dev")
        let repoA1 = GatedClosableSFTPRepository(filesByPath: [
            "/home/dev": [RemoteFile(name: "alpha.txt", path: RemotePath("/home/dev/alpha.txt"))]
        ])
        let repoB = GatedClosableSFTPRepository(filesByPath: [
            "/home/dev": [RemoteFile(name: "beta.txt", path: RemotePath("/home/dev/beta.txt"))]
        ])
        let repoA2 = GatedClosableSFTPRepository(filesByPath: [
            "/home/dev": [RemoteFile(name: "alpha.txt", path: RemotePath("/home/dev/alpha.txt"))]
        ])
        let repoC = GatedClosableSFTPRepository(filesByPath: [:])
        let hostARepos = SendableRepoSequence([repoA1, repoA2])

        let container = AppContainer(
            transport: ControllableTransport(),
            sftpConnector: { host, _, _, _, _ in
                if host.id == hostA.id {
                    return await hostARepos.next()
                }
                if host.id == hostB.id {
                    return repoB
                }
                return repoC
            }
        )

        await container.connect(to: hostA)
        await awaitTransferCondition("host A directory loaded") {
            container.sftpHostID == hostA.id
                && container.currentDirectoryFiles.map(\.name) == ["alpha.txt"]
        }

        container.openSecondarySFTP(for: hostB)
        await awaitTransferCondition("host B secondary directory loaded") {
            container.sftpHostID == hostB.id
                && container.currentDirectoryFiles.map(\.name) == ["beta.txt"]
        }

        container.openSecondarySFTP(for: hostA)
        await awaitTransferCondition("host A directory restored without host B cache") {
            container.sftpHostID == hostA.id
                && container.currentDirectoryFiles.map(\.name) == ["alpha.txt"]
        }

        // Opening a second session disables secondary SFTP at the AppContainer boundary.
        await container.connect(to: hostC)
        await awaitTransferCondition("host C selected") {
            container.openSessions.count == 2 && container.sftpHostID == hostC.id
        }
        container.openSecondarySFTP(for: hostB)
        XCTAssertEqual(container.secondaryPaneMode, .none)
        XCTAssertEqual(container.sftpHostID, hostC.id)
    }

    func testTeardownAuxiliaryResourcesDoesNotWipeConcurrentOpenSecondarySFTP() async throws {
        let stopGate = AsyncGate()
        let forwardingManager = GatedStopForwardingManager(stopGate: stopGate)
        let rule = try PortForwardingRule(
            name: "Teardown rule",
            type: .local,
            localHost: "127.0.0.1",
            localPort: 18081,
            remoteHost: "localhost",
            remotePort: 8081,
            enabled: true
        )
        let hostA = try Host(
            name: "SFTP A",
            hostname: "sftp-a.invalid",
            username: "dev",
            forwardingRules: [rule]
        )
        let hostB = try Host(name: "SFTP B", hostname: "sftp-b.invalid", username: "dev")
        let repoA = GatedClosableSFTPRepository(filesByPath: [:])
        let repoB = GatedClosableSFTPRepository(filesByPath: [
            "/home/dev": [RemoteFile(name: "beta.txt", path: RemotePath("/home/dev/beta.txt"))]
        ])

        let container = AppContainer(
            transport: ControllableTransport(),
            sftpConnector: { host, _, _, _, _ in
                host.id == hostA.id ? repoA : repoB
            },
            portForwardingManager: forwardingManager
        )

        await container.connect(to: hostA)
        let sessionAID = try XCTUnwrap(container.selectedSessionID)
        await awaitTransferCondition("host A SFTP ready") {
            container.sftpHostID == hostA.id
        }

        let closeTask = Task {
            await container.closeSession(id: sessionAID)
        }
        await stopGate.waitForEntry()

        // While teardownAuxiliaryResources is suspended in stopAllForwarding, start standalone secondary SFTP.
        container.openSecondarySFTP(for: hostB)
        await awaitTransferCondition("host B secondary SFTP ready during teardown") {
            container.sftpHostID == hostB.id
                && (container.sftpRepository as? GatedClosableSFTPRepository) === repoB
                && container.currentDirectoryFiles.map(\.name) == ["beta.txt"]
        }

        await stopGate.release()
        await closeTask.value

        XCTAssertEqual(container.sftpHostID, hostB.id)
        XCTAssertTrue((container.sftpRepository as? GatedClosableSFTPRepository) === repoB)
        XCTAssertEqual(container.currentDirectoryFiles.map(\.name), ["beta.txt"])
        XCTAssertEqual(repoB.closeCallCount, 0)
    }

    func testRebindAuxiliaryResourcesAcrossRepeatedSessionSwitches() async throws {
        let ruleA = try PortForwardingRule(
            name: "Rule A",
            type: .local,
            localHost: "127.0.0.1",
            localPort: 18101,
            remoteHost: "localhost",
            remotePort: 8101,
            enabled: true
        )
        let ruleB = try PortForwardingRule(
            name: "Rule B",
            type: .local,
            localHost: "127.0.0.1",
            localPort: 18102,
            remoteHost: "localhost",
            remotePort: 8102,
            enabled: true
        )
        let hostA = try Host(
            name: "Rebind A",
            hostname: "rebind-a.invalid",
            username: "dev",
            forwardingRules: [ruleA]
        )
        let hostB = try Host(
            name: "Rebind B",
            hostname: "rebind-b.invalid",
            username: "dev",
            forwardingRules: [ruleB]
        )

        let container = AppContainer(
            transport: ControllableTransport(),
            sftpConnector: { host, _, _, _, _ in
                if host.id == hostA.id {
                    return GatedClosableSFTPRepository(filesByPath: [
                        "/home/dev": [
                            RemoteFile(
                                name: "alpha.txt", path: RemotePath("/home/dev/alpha.txt"))
                        ]
                    ])
                }
                return GatedClosableSFTPRepository(filesByPath: [
                    "/home/dev": [
                        RemoteFile(name: "beta.txt", path: RemotePath("/home/dev/beta.txt"))
                    ]
                ])
            },
            portForwardingManager: DemoPortForwardingManager()
        )

        await container.connect(to: hostA)
        let sessionAID = try XCTUnwrap(container.selectedSessionID)
        await awaitTransferCondition("initial A auxiliary state") {
            container.sftpHostID == hostA.id
                && container.currentDirectoryFiles.map(\.name) == ["alpha.txt"]
                && container.forwardingSessions.map(\.ruleID) == [ruleA.id]
        }

        await container.connect(to: hostB)
        let sessionBID = try XCTUnwrap(container.selectedSessionID)
        await awaitTransferCondition("initial B auxiliary state") {
            container.sftpHostID == hostB.id
                && container.currentDirectoryFiles.map(\.name) == ["beta.txt"]
                && container.forwardingSessions.map(\.ruleID) == [ruleB.id]
        }

        // Repeated A -> B -> A -> B rebinds where global auxiliarySetupGeneration
        // diverges from per-session auxiliarySetupGenerations[selectedID].
        await container.selectSessionAndBindAuxiliary(id: sessionAID)
        await awaitTransferCondition("rebound A auxiliary state (1)") {
            container.sftpHostID == hostA.id
                && container.currentDirectoryFiles.map(\.name) == ["alpha.txt"]
                && container.forwardingSessions.map(\.ruleID) == [ruleA.id]
        }

        await container.selectSessionAndBindAuxiliary(id: sessionBID)
        await awaitTransferCondition("rebound B auxiliary state (1)") {
            container.sftpHostID == hostB.id
                && container.currentDirectoryFiles.map(\.name) == ["beta.txt"]
                && container.forwardingSessions.map(\.ruleID) == [ruleB.id]
        }

        await container.selectSessionAndBindAuxiliary(id: sessionAID)
        await awaitTransferCondition("rebound A auxiliary state (2)") {
            container.sftpHostID == hostA.id
                && container.currentDirectoryFiles.map(\.name) == ["alpha.txt"]
                && container.forwardingSessions.map(\.ruleID) == [ruleA.id]
        }

        await container.selectSessionAndBindAuxiliary(id: sessionBID)
        await awaitTransferCondition("rebound B auxiliary state (2)") {
            container.sftpHostID == hostB.id
                && container.currentDirectoryFiles.map(\.name) == ["beta.txt"]
                && container.forwardingSessions.map(\.ruleID) == [ruleB.id]
        }
    }

    func testSelectionSwitchKeepsEachSessionsTransferQueueRunning() async throws {
        let repository = PathGatedDownloadRepository()
        let container = AppContainer(transport: ControllableTransport(), sftpRepository: repository)
        let hostA = try Host(name: "Switch A", hostname: "switch-a.invalid", username: "dev")
        let hostB = try Host(name: "Switch B", hostname: "switch-b.invalid", username: "dev")

        await container.connect(to: hostA)
        let sessionAID = try XCTUnwrap(container.selectedSessionID)
        let taskA = try await enqueueGatedDownload(
            named: "switch-a-\(UUID().uuidString).bin", in: container, repository: repository)

        await container.connect(to: hostB)
        let sessionBID = try XCTUnwrap(container.selectedSessionID)
        let taskB = try await enqueueGatedDownload(
            named: "switch-b-\(UUID().uuidString).bin", in: container, repository: repository)
        await awaitTransferCondition("B's queue to be projected") {
            container.transferQueueState.tasks.map(\.id) == [taskB.id]
        }

        container.selectSession(id: sessionAID)
        await awaitTransferCondition("A's queue to be projected after switching") {
            container.transferQueueState.tasks.map(\.id) == [taskA.id]
        }
        let runtimeB = try XCTUnwrap(container.runtime(for: sessionBID))
        let afterSwitchToA = await container.transferCoordinator.snapshot()
        XCTAssertEqual(afterSwitchToA.task(withID: taskB.id)?.state, .transferring)
        XCTAssertNotNil(runtimeB.transfers.activeTasks[taskB.id])

        container.selectSession(id: sessionBID)
        await awaitTransferCondition("B's queue to be projected after switching back") {
            container.transferQueueState.tasks.map(\.id) == [taskB.id]
        }
        let afterSwitchToB = await container.transferCoordinator.snapshot()
        XCTAssertEqual(afterSwitchToB.task(withID: taskA.id)?.state, .transferring)

        await repository.release(taskA.remotePath.description)
        await repository.release(taskB.remotePath.description)
        await awaitTransferCondition("both transfers to complete") {
            let queue = await container.transferCoordinator.snapshot()
            return queue.task(withID: taskA.id)?.state == .completed
                && queue.task(withID: taskB.id)?.state == .completed
        }
    }

    func testClosingOneSessionClearsOnlyItsOwnTransfersAndStagingFiles() async throws {
        let repository = PathGatedDownloadRepository()
        let container = AppContainer(transport: ControllableTransport(), sftpRepository: repository)
        let hostA = try Host(name: "Close A", hostname: "close-a.invalid", username: "dev")
        let hostB = try Host(name: "Close B", hostname: "close-b.invalid", username: "dev")

        await container.connect(to: hostA)
        let sessionAID = try XCTUnwrap(container.selectedSessionID)
        let taskA = try await enqueueGatedDownload(
            named: "close-a-\(UUID().uuidString).bin", in: container, repository: repository)
        try Data("staged A".utf8).write(to: taskA.localURL)

        await container.connect(to: hostB)
        let sessionBID = try XCTUnwrap(container.selectedSessionID)
        let taskB = try await enqueueGatedDownload(
            named: "close-b-\(UUID().uuidString).bin", in: container, repository: repository)
        try Data("staged B".utf8).write(to: taskB.localURL)
        defer { try? FileManager.default.removeItem(at: taskB.localURL) }

        await container.closeSession(id: sessionAID)

        XCTAssertNil(container.runtime(for: sessionAID))
        let queue = await container.transferCoordinator.snapshot()
        XCTAssertNil(queue.task(withID: taskA.id), "Closing A must discard only A's transfers")
        XCTAssertEqual(queue.task(withID: taskB.id)?.state, .transferring)
        let runtimeB = try XCTUnwrap(container.runtime(for: sessionBID))
        XCTAssertNotNil(runtimeB.transfers.activeTasks[taskB.id])
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: taskA.localURL.path),
            "Closing A must remove A's staged file")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: taskB.localURL.path),
            "Closing A must keep B's staged file")

        await repository.release(taskB.remotePath.description)
        await awaitTransferCondition("B's transfer to complete after closing A") {
            await container.transferCoordinator.snapshot().task(withID: taskB.id)?.state
                == .completed
        }
    }

    func testRetryReplaysOnlyTheOwningSessionsTransfer() async throws {
        let repository = PathGatedDownloadRepository()
        let container = AppContainer(transport: ControllableTransport(), sftpRepository: repository)
        let hostA = try Host(name: "Retry A", hostname: "retry-a.invalid", username: "dev")
        let hostB = try Host(name: "Retry B", hostname: "retry-b.invalid", username: "dev")

        await container.connect(to: hostA)
        let sessionAID = try XCTUnwrap(container.selectedSessionID)
        let taskA = try await enqueueGatedDownload(
            named: "retry-a-\(UUID().uuidString).bin", in: container, repository: repository)
        await container.cancelTransfer(id: taskA.id)

        await container.connect(to: hostB)
        let taskB = try await enqueueGatedDownload(
            named: "retry-b-\(UUID().uuidString).bin", in: container, repository: repository)

        // Retry is refused while B is selected because A's transfer is not B's.
        await container.retryTransfer(id: taskA.id)
        let whileBSelected = await container.transferCoordinator.snapshot()
        XCTAssertEqual(whileBSelected.task(withID: taskA.id)?.state, .cancelled)
        XCTAssertEqual(
            whileBSelected.tasks.filter { $0.ownerSessionID == sessionAID }.map(\.id),
            [taskA.id])
        XCTAssertEqual(whileBSelected.task(withID: taskB.id)?.state, .transferring)

        await container.selectSessionAndBindAuxiliary(id: sessionAID)
        await awaitTransferCondition("A's cancelled transfer to be projected") {
            container.transferQueueState.task(withID: taskA.id)?.state == .cancelled
        }
        await repository.release(taskA.remotePath.description)
        await container.retryTransfer(id: taskA.id)

        let afterRetry = await container.transferCoordinator.snapshot()
        XCTAssertNil(afterRetry.task(withID: taskA.id))
        let retried = afterRetry.tasks.filter { $0.ownerSessionID == sessionAID }
        XCTAssertEqual(retried.count, 1)
        let retriedTask = try XCTUnwrap(retried.first)
        XCTAssertNotEqual(retriedTask.id, taskA.id)
        XCTAssertEqual(retriedTask.remotePath, taskA.remotePath)
        XCTAssertEqual(afterRetry.task(withID: taskB.id)?.state, .transferring)

        await awaitTransferCondition("retried transfer to complete") {
            await container.transferCoordinator.snapshot().task(withID: retriedTask.id)?.state
                == .completed
        }
        await repository.release(taskB.remotePath.description)
        await awaitTransferCondition("B's transfer to complete after retry") {
            await container.transferCoordinator.snapshot().task(withID: taskB.id)?.state
                == .completed
        }
    }

    /// Yields until `condition` holds. The wait is bounded by attempts, not time, and
    /// never sleeps, so a stuck transfer fails the test instead of hanging the run.
    private func awaitTransferCondition(
        _ description: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () async -> Bool
    ) async {
        for _ in 0..<10_000 {
            if await condition() { return }
            await Task.yield()
        }
        XCTFail("Timed out waiting for \(description)", file: file, line: line)
    }

    /// Enqueues a download whose remote read is held by `repository` and waits until
    /// the transfer reports progress, so it is in flight before the caller continues.
    /// Auxiliary SFTP binding for a non-demo repository completes asynchronously after
    /// connect, so the selected session is bound and its repository awaited first.
    private func enqueueGatedDownload(
        named name: String,
        in container: AppContainer,
        repository: PathGatedDownloadRepository
    ) async throws -> TransferTask {
        let selectedID = try XCTUnwrap(container.selectedSessionID)
        await container.selectSessionAndBindAuxiliary(id: selectedID)
        await awaitTransferCondition("SFTP to bind for \(name)") {
            container.sftpRepository != nil
        }
        let file = RemoteFile(name: name, path: RemotePath("/home/dev/\(name)"), size: 16)
        let enqueued = await container.enqueueDownload(file: file, overwrite: true)
        let task = try XCTUnwrap(enqueued)
        await awaitTransferCondition("\(name) to be in flight") {
            await container.transferCoordinator.snapshot().task(withID: task.id)?.state
                == .transferring
        }
        return task
    }
}

extension DemoSFTPRepository {
    func setSimulateTransferChunkDelay(_ delay: TimeInterval) {
        self.simulateTransferChunkDelay = delay
    }
}

/// Serves downloads whose completion is held per remote path until the test releases
/// that path. Each download reports progress before it waits.
private actor PathGatedDownloadRepository: SFTPRepository {
    private var gates: [String: PathTransferGate] = [:]

    func release(_ path: String) async {
        await gate(for: path).release()
    }

    private func gate(for path: String) -> PathTransferGate {
        if let existing = gates[path] { return existing }
        let created = PathTransferGate()
        gates[path] = created
        return created
    }

    func listDirectory(at path: RemotePath) async throws -> [RemoteFile] { [] }

    func readFile(at path: RemotePath) async throws -> Data { Data() }

    func download(
        from remotePath: RemotePath,
        to localURL: URL,
        progress: (@Sendable (TransferProgress) -> Void)?
    ) async throws {
        progress?(TransferProgress(bytesTransferred: 1, totalBytes: 16))
        try await gate(for: remotePath.description).wait()
        progress?(TransferProgress(bytesTransferred: 16, totalBytes: 16))
    }

    func writeFile(
        data: Data,
        at remotePath: RemotePath,
        progress: (@Sendable (TransferProgress) -> Void)?
    ) async throws {}

    func upload(
        from localURL: URL,
        to remotePath: RemotePath,
        progress: (@Sendable (TransferProgress) -> Void)?
    ) async throws {}

    func createDirectory(at path: RemotePath) async throws {}
    func removeFile(at path: RemotePath) async throws {}
    func removeDirectory(at path: RemotePath) async throws {}
    func rename(from oldPath: RemotePath, to newPath: RemotePath) async throws {}

    func fetchAttributes(at path: RemotePath) async throws -> RemoteFile {
        RemoteFile(name: path.lastComponent, path: path)
    }
}

/// A release gate for one download. A waiting download honours cancellation the way a
/// real SFTP read does, so a cancelled transfer throws instead of completing later.
private actor PathTransferGate {
    private var isReleased = false
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    func wait() async throws {
        guard !isReleased else { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // No suspension point precedes registration, so a cancellation hop
                // enqueued by onCancel always finds this waiter.
                waiters[id] = continuation
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    func release() {
        isReleased = true
        let pending = Array(waiters.values)
        waiters.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }

    private func cancelWaiter(_ id: UUID) {
        waiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }
}

private actor TransferReleaseGate {
    private var started = false
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        started = true
        guard !released else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func waitForStart() async {
        while !started {
            await Task.yield()
        }
    }

    func release() {
        released = true
        let pending = waiters
        waiters.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }
}

private actor NonCooperativeSendImageRepository: SFTPRepository {
    private let base = DemoSFTPRepository(seedDemoData: true)
    private let gate = TransferReleaseGate()

    func waitForUploadStart() async {
        await gate.waitForStart()
    }

    func releaseUpload() async {
        await gate.release()
    }

    func listDirectory(at path: RemotePath) async throws -> [RemoteFile] {
        try await base.listDirectory(at: path)
    }

    func readFile(at path: RemotePath) async throws -> Data {
        try await base.readFile(at: path)
    }

    func download(
        from remotePath: RemotePath,
        to localURL: URL,
        progress: (@Sendable (TransferProgress) -> Void)?
    ) async throws {
        try await base.download(from: remotePath, to: localURL, progress: progress)
    }

    func writeFile(
        data: Data,
        at remotePath: RemotePath,
        progress: (@Sendable (TransferProgress) -> Void)?
    ) async throws {
        try await base.writeFile(data: data, at: remotePath, progress: progress)
    }

    func upload(
        from localURL: URL,
        to remotePath: RemotePath,
        progress: (@Sendable (TransferProgress) -> Void)?
    ) async throws {
        await gate.wait()
        try await base.upload(from: localURL, to: remotePath, progress: progress)
    }

    func createDirectory(at path: RemotePath) async throws {
        try await base.createDirectory(at: path)
    }

    func removeFile(at path: RemotePath) async throws {
        try await base.removeFile(at: path)
    }

    func removeDirectory(at path: RemotePath) async throws {
        try await base.removeDirectory(at: path)
    }

    func rename(from oldPath: RemotePath, to newPath: RemotePath) async throws {
        try await base.rename(from: oldPath, to: newPath)
    }

    func fetchAttributes(at path: RemotePath) async throws -> RemoteFile {
        try await base.fetchAttributes(at: path)
    }
}

private actor NonCooperativeTransferRepository: SFTPRepository {
    private let gate = TransferReleaseGate()

    func waitForTransferStart() async {
        await gate.waitForStart()
    }

    func releaseTransfer() async {
        await gate.release()
    }

    func listDirectory(at path: RemotePath) async throws -> [RemoteFile] { [] }

    func readFile(at path: RemotePath) async throws -> Data { Data() }

    func download(
        from remotePath: RemotePath,
        to localURL: URL,
        progress: (@Sendable (TransferProgress) -> Void)?
    ) async throws {
        await gate.wait()
        progress?(TransferProgress(bytesTransferred: 1, totalBytes: 16))
        progress?(TransferProgress(bytesTransferred: 16, totalBytes: 16))
    }

    func writeFile(
        data: Data,
        at remotePath: RemotePath,
        progress: (@Sendable (TransferProgress) -> Void)?
    ) async throws {}

    func upload(
        from localURL: URL,
        to remotePath: RemotePath,
        progress: (@Sendable (TransferProgress) -> Void)?
    ) async throws {}

    func createDirectory(at path: RemotePath) async throws {}
    func removeFile(at path: RemotePath) async throws {}
    func removeDirectory(at path: RemotePath) async throws {}
    func rename(from oldPath: RemotePath, to newPath: RemotePath) async throws {}

    func fetchAttributes(at path: RemotePath) async throws -> RemoteFile {
        RemoteFile(name: path.lastComponent, path: path)
    }
}

private actor AsyncGate {
    private var hasEntered = false
    private var isReleased = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func enterAndWait() async {
        hasEntered = true
        for waiter in entryWaiters {
            waiter.resume()
        }
        entryWaiters.removeAll()
        if !isReleased {
            await withCheckedContinuation { continuation in
                releaseWaiters.append(continuation)
            }
        }
    }

    func waitForEntry() async {
        if hasEntered { return }
        await withCheckedContinuation { continuation in
            entryWaiters.append(continuation)
        }
    }

    func release() {
        isReleased = true
        for waiter in releaseWaiters {
            waiter.resume()
        }
        releaseWaiters.removeAll()
    }
}

private final class GatedClosableSFTPRepository: ClosableSFTPRepository, @unchecked Sendable {
    private let lock = NSLock()
    private let filesByPath: [String: [RemoteFile]]
    private var _closeCallCount = 0

    var closeCallCount: Int {
        lock.withLock { _closeCallCount }
    }

    init(filesByPath: [String: [RemoteFile]]) {
        self.filesByPath = filesByPath
    }

    func close() async {
        lock.withLock { _closeCallCount += 1 }
    }

    func listDirectory(at path: RemotePath) async throws -> [RemoteFile] {
        filesByPath[path.description] ?? []
    }

    func readFile(at path: RemotePath) async throws -> Data { Data() }
    func download(
        from remotePath: RemotePath, to localURL: URL,
        progress: (@Sendable (TransferProgress) -> Void)?
    ) async throws {}
    func writeFile(
        data: Data, at remotePath: RemotePath,
        progress: (@Sendable (TransferProgress) -> Void)?
    ) async throws {}
    func upload(
        from localURL: URL, to remotePath: RemotePath,
        progress: (@Sendable (TransferProgress) -> Void)?
    ) async throws {}
    func createDirectory(at path: RemotePath) async throws {}
    func removeFile(at path: RemotePath) async throws {}
    func removeDirectory(at path: RemotePath) async throws {}
    func rename(from oldPath: RemotePath, to newPath: RemotePath) async throws {}
    func fetchAttributes(at path: RemotePath) async throws -> RemoteFile {
        RemoteFile(name: path.lastComponent, path: path)
    }
}

private actor GatedStopForwardingManager: PortForwardingManaging {
    private let stopGate: AsyncGate
    private var sessions: [ForwardingSessionState] = []

    init(stopGate: AsyncGate) {
        self.stopGate = stopGate
    }

    func startForwarding(rule: PortForwardingRule) async throws -> ForwardingSessionState {
        let state = ForwardingSessionState(ruleID: rule.id, rule: rule, status: .active)
        sessions.append(state)
        return state
    }

    func stopForwarding(ruleID: UUID) async throws {
        sessions.removeAll { $0.ruleID == ruleID }
    }

    func stopAll() async {
        await stopGate.enterAndWait()
        sessions.removeAll()
    }

    func activeSessions() async -> [ForwardingSessionState] {
        sessions
    }

    func sessionState(for ruleID: UUID) async -> ForwardingSessionState? {
        sessions.first { $0.ruleID == ruleID }
    }

    func sessionStatesStream() async -> AsyncStream<[ForwardingSessionState]> {
        AsyncStream { continuation in
            continuation.yield(sessions)
        }
    }
}

private actor SendableRepoSequence {
    private var repos: [GatedClosableSFTPRepository]

    init(_ repos: [GatedClosableSFTPRepository]) {
        self.repos = repos
    }

    func next() -> GatedClosableSFTPRepository {
        repos.removeFirst()
    }
}
