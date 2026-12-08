import Foundation
import Testing

@testable import MinionsPresentation

/// Help → Ask: the bundled docs corpus, retrieval and the grounded prompt.
@Suite struct HelpAssistantTests {
    // MARK: corpus

    @Test func technicalIntentRaisesDeveloperDocs() {
        let chunks: [HelpChunk] = [
            .init(
                id: "docs/user/a.md#0",
                document: "Guide",
                heading: "Training",
                text: "Train an adapter from a folder of images."
            ),
            .init(
                id: "docs/dev/b.md#0",
                document: "Technical reference",
                heading: "Training",
                text: "Training minimises the flow-matching loss."
            ),
        ]
        let r = HelpRetriever(chunks: chunks)
        #expect(r.search("how do I start training").first?.document == "Guide")
        #expect(r.search("how does training work under the hood").first?.document == "Technical reference")
    }

    @Test func corpusShipsTheCuratedDocsOnly() {
        let paths = HelpCorpus.documents.map(\.path)
        #expect(paths == HelpCorpus.manifest)
        #expect(paths.contains("docs/user/index.md"))
        #expect(!paths.contains { $0.contains("release") || $0.contains("HANDOVER") })
        #expect(HelpCorpus.documents.allSatisfy { !$0.title.isEmpty && !$0.text.isEmpty })
    }

    /// The embedded copy matches the docs on disk — regenerate with `<cli> help-corpus`.
    @Test func corpusIsInSyncWithTheDocsFolder() throws {
        // INSTANTIATE: the repo root, three levels above this file in a project (Tests/<Target>/<File>).
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        for doc in HelpCorpus.documents {
            let disk = try String(contentsOf: root.appendingPathComponent(doc.path), encoding: .utf8)
            #expect(disk == doc.text, "\(doc.path) changed — run `<cli> help-corpus`")
        }
    }

    /// Nothing personal ships in the app: no home paths, e-mail addresses, IPs, or the signing /
    /// notarisation identifiers that live in the release docs.
    @Test func corpusHasNoPersonalOrReleaseDetails() {
        let generic = PrivacyRedactor(context: .init())
        for doc in HelpCorpus.documents {
            #expect(
                generic.redact(doc.text) == doc.text,
                "\(doc.path) has something the redactor would remove"
            )
            // The developer's account and domain names, and absolute home paths.
            for term in ["notary", "@gmail", "@outlook", "willdee", "fiditenemini", "/Users/"] {
                #expect(!doc.text.lowercased().contains(term.lowercased()), "\(doc.path) mentions \(term)")
            }
        }
    }

    @Test func chunksFollowHeadingsSkipImagesAndStayBounded() {
        let doc = HelpDocument(
            path: "docs/user/x.md",
            text: """
                # Guide

                Intro line.

                ## Alpha

                Alpha text.
                ![shot](../assets/a.png)

                ```sh
                # not a heading
                run it
                ```

                ### Beta

                \(String(repeating: "Beta words here. ", count: 30))

                \(String(repeating: "More beta words. ", count: 30))
                """
        )
        #expect(doc.title == "Guide")
        let chunks = HelpCorpus.chunks(of: doc, maxChars: 600)
        #expect(chunks.map(\.heading) == ["Guide", "Alpha", "Alpha › Beta", "Alpha › Beta"])
        #expect(chunks[1].text.contains("# not a heading"))
        #expect(!chunks.contains { $0.text.contains("![shot]") })
        #expect(chunks.allSatisfy { $0.text.count <= 600 })
        #expect(Set(chunks.map(\.id)).count == chunks.count)
    }

    /// The user guide's App section leads paragraphs with bold titles instead of headings; each
    /// becomes its own section so retrieval can rank "Train screen" above the rest of "App".
    @Test func boldParagraphLeadsStartSubsections() {
        let doc = HelpDocument(
            path: "docs/user/x.md",
            text: """
                # Guide

                ## App

                Intro.

                **Train screen.** Train an adapter.
                More train text.

                **Upscale (Gallery → Upscale…).** Enlarges an image.

                - **Not a heading** in a list.
                Some **bold** mid-line.
                """
        )
        let chunks = HelpCorpus.chunks(of: doc)
        #expect(chunks.map(\.heading) == ["App", "App › Train screen", "App › Upscale"])
        #expect(chunks[1].text.hasPrefix("**Train screen.** Train an adapter."))
        #expect(chunks[2].text.contains("Not a heading"))
    }

    // MARK: retrieval

    let product = HelpProduct(name: "Demo", summary: "a Mac app for testing", modelName: "Qwen3.5")

    let sample: [HelpChunk] = [
        .init(
            id: "a",
            document: "Guide",
            heading: "Upscaling",
            text: "ESRGAN doubles an image in seconds; VOSR2 is generative."
        ),
        .init(
            id: "b",
            document: "Guide",
            heading: "Recommended settings",
            text: "Turbo uses CFG 1 and 8 steps. Raw uses CFG 3.5, 52 steps."
        ),
        .init(
            id: "c",
            document: "Guide",
            heading: "Training a LoRA",
            text: "Pick a folder of images with captions, rank and steps."
        ),
    ]

    @Test func retrievalRanksByTermsAndHeadings() {
        let r = HelpRetriever(chunks: sample)
        #expect(r.search("How do I upscale an image?").first?.id == "a")
        #expect(r.search("what cfg should turbo use").first?.id == "b")
        #expect(r.search("training loras").first?.id == "c")
        #expect(r.search("the and of").isEmpty)
        #expect(r.search("quantum chromodynamics").isEmpty)
    }

    /// Regression (found while porting to MossForge): synonyms were keyed and valued unstemmed but
    /// looked up after stemming — "image" stems to "imag", "picture" to "pictur" — so none matched.
    @Test func synonymsMatchAfterStemming() {
        for (said, docs) in [
            ("photo", "image"), ("pictures", "images"), ("pic", "image"), ("enlarge", "upscale"),
            ("upscaler", "upscaling"),
        ] {
            #expect(HelpRetriever.terms(said) == HelpRetriever.terms(docs), "\(said) ≈ \(docs)")
        }
        let r = HelpRetriever(chunks: [
            .init(
                id: "img",
                document: "Guide",
                heading: "Gallery",
                text: "Every image lands in the gallery."
            ),
            .init(id: "other", document: "Guide", heading: "Server", text: "The server listens on loopback."),
        ])
        #expect(r.search("where do my photos go?").first?.id == "img")
        // "a" is the upscaling chunk.
        #expect(HelpRetriever(chunks: sample).search("enlarge a picture").first?.id == "a")
    }

    /// MLX-Minions' own questions land on the right section of the shipped guide.
    @Test func realQuestionsFindTheirSections() {
        let r = HelpRetriever(chunks: HelpCorpus.chunks)
        let cases: [(String, String)] = [
            ("how do I let an agent use the internet", "web"),
            ("how do I apply the files a task changed", "apply"),
            ("where do saved artifacts go", "Artifacts"),
            ("how can I check the audit log was not tampered with", "Audit"),
            ("how do I switch to another model", "Models"),
            ("How do I add models to the app?", "Add a model"),
            // The user-guide restructure (23 Nov): questions that used to land elsewhere.
            ("How do I create a new agent?", "Create an agent"),
            ("How do I delete an agent?", "delete it"),
            ("How do I give an agent a model?", "choose its model"),
            ("How do I start a task?", "Start a task"),
            ("How do I remove a model?", "Remove a model"),
            ("Where are my files stored?", "stored"),
            ("How do I make agents work together?", "working together"),
            ("How do I let an agent read my project folder?", "Start a task"),
            ("How do I change the theme?", "theme"),
            ("How do I tune a model?", "Tun"),
            ("How do I continue a finished task?", "Continue a task"),
            ("How do I turn on the depth loop for Qwen4?", "Depth loop"),
            // D-108: the Xcode agent trial.
            ("how do I add an agent to xcode", "Xcode"),
            ("use it as a coding agent in Xcode", "Xcode"),
            // D-103: the Training Example menu.
            ("How do I keep a task as a training example?", "training example"),
            ("which tasks are used for fine-tuning", "training example"),
            ("how do I send a bug report", "Feedback"),
            ("can a bot run code on my mac", "sandbox"),
            ("how do I make my own colour theme", "theme"),
            ("how do I pause all agents", "pause them"),
            ("how can I see exactly what an agent did", "Safety Monitor"),
            // UAT 26 Nov: projects, deleting tasks, starting services.
            ("How do I delete a task?", "delete tasks"),
            ("How do I put a task in a project?", "projects"),
            ("how do I start the container service", "services that are not running"),
            // starter-teams (D-093).
            ("Is there a ready-made team for data analysis?", "Add a ready-made team"),
            ("Which starter teams are there?", "Add a ready-made team"),
            ("How do I share a team with a colleague?", "Share a team"),
            // D-099, D-100.
            ("How can the Improver read my feedback?", "feedback"),
            ("How do I use a model running in LM Studio or oMLX?", "external engine"),
            // UAT 28 Nov (D-080): team colours, collapsing, order.
            ("How do I give a team a colour?", "Colour, collapse and arrange teams"),
            ("how do I collapse a team", "Colour, collapse and arrange teams"),
            ("How do I reorder teams?", "arrange teams"),
            // 30 Nov: images, PDFs, screenshots, the memory and the Improver.
            ("Can an agent read a PDF?", "images"),
            ("can an agent take a screenshot of a website", "images"),
            ("What does the Coach remember?", "Coach remembers"),
            ("How do I let the Improver suggest changes?", "Improver"),
            // hf-onboarding (D-136).
            ("How do I download the recommended models?", "recommended models"),
            ("where do I put my hugging face token", "recommended models"),
        ]
        for (question, expected) in cases {
            let top = r.search(question).prefix(3).map(\.title)
            #expect(top.contains { $0.localizedCaseInsensitiveContains(expected) }, "\(question) → \(top)")
        }
    }

    @Test func britishAndAmericanSpellingsMatch() {
        #expect(HelpRetriever.terms("quantised") == HelpRetriever.terms("quantized"))
        #expect(
            HelpRetriever.terms("dequantises normalisation")
                == HelpRetriever.terms("dequantizes normalization")
        )
    }

    @Test func retrievalRespectsTheBudget() {
        let r = HelpRetriever(chunks: sample)
        let hits = r.search("image cfg steps captions", limit: 3, budget: 80)
        #expect(hits.count == 1)
    }

    /// Short follow-ups ("and for Base?") borrow the previous question's terms.
    @Test func followUpsBorrowThePreviousQuestion() {
        let history: [HelpMessage] = [
            .init(.user, "What CFG should I use with Turbo?"), .init(.assistant, "CFG 1."),
        ]
        #expect(
            HelpAssistantPrompt.retrievalQuery(question: "and for Raw?", history: history)
                == "and for Raw? What CFG should I use with Turbo?"
        )
        #expect(
            HelpAssistantPrompt.retrievalQuery(
                question: "How do I train a LoRA on a folder of photos?",
                history: history
            )
                == "How do I train a LoRA on a folder of photos?"
        )
    }

    // MARK: prompt

    @Test func promptGroundsTheAnswerInNumberedExcerpts() {
        let history = (0..<10).map { HelpMessage($0 % 2 == 0 ? .user : .assistant, "turn \($0)") }
        let messages = HelpAssistantPrompt.messages(
            product: product,
            question: "How do I upscale?",
            history: history,
            excerpts: [sample[0], sample[1]],
            appState: "backend mlx"
        )
        #expect(messages.first?.role == .system)
        let system = messages[0].content
        #expect(system.contains("[1] Guide › Upscaling\nESRGAN doubles"))
        #expect(system.contains("[2] Guide › Recommended settings"))
        #expect(system.contains("only the documentation"))
        #expect(system.contains("backend mlx"))
        #expect(
            system.hasPrefix("You are Demo Help, the built-in assistant of Demo — a Mac app for testing.")
        )
        #expect(messages.last == HelpMessage(.user, "How do I upscale?"))
        #expect(messages.count == 1 + HelpAssistantPrompt.historyTurns + 1)
        #expect(messages[1].role == .user)  // history never starts on an assistant turn
    }

    @Test func promptWithoutExcerptsSaysSo() {
        let system = HelpAssistantPrompt.messages(
            product: product,
            question: "q",
            history: [],
            excerpts: [],
            appState: nil
        )[0].content
        #expect(system.contains("No documentation matched"))
    }
}
