import Foundation
import SkilliCore

extension SnippetLibrary {
    /// "my iban", "adresse bureau": the decision model picks among the
    /// snippets, each told by its name, keyword and first 80 characters as
    /// written (`SnippetMeaning`); more than one question holds are first
    /// narrowed to the kinds the request names (`MeaningNarrowing`), then
    /// asked in parts (`MeaningRounds`). Only on ⇥ in Search Snippets
    /// (Settings → Snippets); nil when no key answered. `maybe`: none
    /// picked, the snippet "none" narrowly won over (`SnippetMeaning.maybe`).
    func searchByMeaning(_ request: String, keys: [DecisionProvider: String]) async -> (snippets: [Snippet], maybe: Snippet?, label: String)? {
        let candidates = MeaningNarrowing(request).narrowed(all, date: { _ in nil }) { snippet, kind in
            MeaningNarrowing.holds(kind, copy: .text, text: snippet.text)
        }
        guard !candidates.isEmpty else { return ([], nil, "") }
        for provider in [DecisionProvider.typeSafe, .openAI] {
            guard let key = keys[provider] else { continue }
            let start = ContinuousClock.now
            do {
                let outcome = try await MeaningRounds.decide(candidates.indices.map(SnippetMeaning.value)) { values in
                    let question = DecisionQuestion(
                        name: "snippet", instructions: SnippetMeaning.instructions,
                        options: values.compactMap { value in
                            Int(value.dropFirst()).map { .init(value: value, description: SnippetMeaning.describe(candidates[$0])) }
                        } + [.init(value: "none", description: "No snippet fits what the user needs")]
                    )
                    let answers = try await DecisionClient.decide([question], input: SnippetMeaning.input(request), provider: provider, key: key)
                    return answers[question.name].map { MeaningRounds.Answer(choice: $0.choice, probabilities: $0.probabilities) }
                }
                guard let answer = outcome?.answer else { continue }
                let picked = SnippetMeaning.picked(answer.probabilities, choice: answer.choice, count: candidates.count).map { candidates[$0] }
                let maybe = SnippetMeaning.maybe(answer.probabilities, choice: answer.choice, count: candidates.count).map { candidates[$0] }
                let elapsed = ContinuousClock.now - start
                let name = provider == .typeSafe ? "Jev" : "Decisions"
                // The request, the names picked and the likeliest answers;
                // never a snippet's text.
                let likeliest = answer.probabilities.sorted { $0.value > $1.value }.prefix(3).map { entry in
                    let shown = entry.key.first == "s" ? Int(entry.key.dropFirst()).flatMap { candidates.indices.contains($0) ? candidates[$0].name : nil } : nil
                    return "\(shown ?? entry.key) \(Int((entry.value * 100).rounded())) %"
                }
                Log.trace("Snippets by meaning “\(request)”: \(candidates.count) snippets"
                          + (outcome.map { $0.questions > 1 ? ", \($0.questions) questions" : "" } ?? "")
                          + ", \(name) picked \(picked.prefix(3).map(\.name))"
                          + (maybe.map { ", maybe \($0.name)" } ?? "") + " \(likeliest) in \(elapsed.compact)")
                return (picked, maybe, "\(name) · \(String(format: "%.2f s", elapsed.milliseconds / 1_000))")
            } catch {
                Log.actions.error("Snippets by meaning with \(provider.rawValue, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        return nil
    }
}
