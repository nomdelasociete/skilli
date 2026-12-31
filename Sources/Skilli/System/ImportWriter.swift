import Foundation
import SkilliCore

/// An import as it was written: what taking it back needs, or what is left
/// of it when that could not be done whole.
struct ImportBatch: Sendable {
    let source: String
    let date: Date
    var snippets: [Snippet] = []
    var quicklinks: [Quicklink] = []
    var copies: [ClipboardStore.Imported] = []

    var isEmpty: Bool { snippets.isEmpty && quicklinks.isEmpty && copies.isEmpty }
    /// "12 snippets, 3 quicklinks and 40 copies".
    var summary: String { ImportPlan.summary(snippets: snippets.count, quicklinks: quicklinks.count, copies: copies.count) }
}

/// Writes what an `ImportPlan` decided in the three stores, and takes it
/// back. Nothing that goes wrong is passed over: what is still there is
/// returned, with the reason, so it can be tried again. Only the stores and
/// SkilliCore: `SkilliStoresTests` make each of them fail.
@MainActor
struct ImportWriter {
    let snippets: SnippetLibrary
    let quicklinks: QuicklinkStore
    let store: ClipboardStore?

    /// An import that stopped. `left`: what it wrote and could not take
    /// back, empty when nothing of it stays.
    struct Stopped: LocalizedError {
        let cause: String
        let left: ImportBatch
        let problem: String?

        var errorDescription: String? {
            guard !left.isEmpty else { return "Nothing was imported: \(cause)" }
            return "The import stopped: \(cause) Still here, as it could not be taken back (\(problem ?? "no reason given")): \(left.summary). Undo beside Last import tries again."
        }
    }

    /// Everything the plan holds, or nothing.
    func write(_ plan: ImportPlan, picture: @escaping @Sendable (String) -> Data?) async throws -> ImportBatch {
        var batch = ImportBatch(source: plan.source.title, date: .now)
        // What the store that failed could not take back itself.
        var left = ImportBatch(source: batch.source, date: batch.date)
        var problem: (any Error)?
        let cause: any Error
        do {
            if !plan.copies.isEmpty, let store {
                batch.copies = try await Task.detached(priority: .userInitiated) { try store.add(imported: plan.copies, picture: picture) }.value
            }
            batch.snippets = try await Task.detached(priority: .userInitiated) { [snippets] in try snippets.add(plan.snippets) }.value
            batch.quicklinks = try quicklinks.add(plan.quicklinks)
            return batch
        } catch let error as ClipboardStore.Unfinished {
            (cause, left.copies, problem) = (error.cause, error.left, error.problem)
        } catch let error as SnippetLibrary.Unfinished {
            (cause, left.snippets, problem) = (error.cause, error.left, error.problem)
        } catch {
            cause = error
        }
        let back = await takeBack(batch)
        left.snippets += back.left.snippets
        left.quicklinks += back.left.quicklinks
        left.copies += back.left.copies
        throw Stopped(cause: Self.sentence(cause), left: left, problem: problem.map(Self.sentence) ?? back.problem)
    }

    /// What `takeBack` did.
    struct TakenBack {
        /// The clipboard history's ids that went.
        var goneCopies: [Int64] = []
        /// What stays, the user's now: "2 snippets"; nil when nothing does.
        var kept: String?
        /// What could not be removed, for another try, and why.
        var left: ImportBatch
        var problem: String?
    }

    /// The import gone, but for what the user changed or used since: the
    /// stores see what was changed, `inUse` names the rest (snippets by
    /// id, quicklinks by theirs). One store that fails does not keep the
    /// others from it.
    func takeBack(_ batch: ImportBatch, snippetsInUse: Set<String> = [], quicklinksInUse: Set<UUID> = []) async -> TakenBack {
        var result = TakenBack(left: ImportBatch(source: batch.source, date: batch.date))
        var problems: [any Error] = []
        var kept = (snippets: 0, quicklinks: 0, copies: 0)
        if !batch.copies.isEmpty, let store {
            do {
                let copies = try await Task.detached(priority: .userInitiated) { try store.takeBack(batch.copies) }.value
                result.goneCopies = copies.gone
                result.left.copies = copies.left
                kept.copies = copies.kept
                if let problem = copies.problem { problems.append(problem) }
            } catch {
                result.left.copies = batch.copies
                problems.append(error)
            }
        }
        if !batch.snippets.isEmpty {
            let files = await Task.detached(priority: .userInitiated) { [snippets] in snippets.takeBack(batch.snippets, inUse: snippetsInUse) }.value
            result.left.snippets = files.left
            kept.snippets = files.kept
            if let problem = files.problem { problems.append(problem) }
        }
        if !batch.quicklinks.isEmpty {
            do {
                kept.quicklinks = try quicklinks.takeBack(batch.quicklinks, inUse: quicklinksInUse).kept
            } catch {
                result.left.quicklinks = batch.quicklinks
                problems.append(error)
            }
        }
        if kept != (0, 0, 0) { result.kept = ImportPlan.summary(snippets: kept.snippets, quicklinks: kept.quicklinks, copies: kept.copies) }
        result.problem = problems.first.map(Self.sentence)
        return result
    }

    /// Its reason, ended by a period.
    private static func sentence(_ error: any Error) -> String {
        let words = error.localizedDescription
        return words.hasSuffix(".") ? words : words + "."
    }
}
