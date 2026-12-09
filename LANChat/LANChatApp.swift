import SwiftUI
import UIKit

struct Message: Codable, Identifiable {
    var id = UUID()
    var role: String
    var text: String
}
struct Conversation: Codable, Identifiable {
    var id = UUID()
    var messages: [Message] = []
    var title: String { String(messages.first(where: { $0.role == "user" })?.text.prefix(64) ?? "New chat") }
}
struct Preferences: Codable {
    var server = ""
    var model = "gemma4-31b-base-q5:latest"
    var mode = "Dialogue"
    var temperature = 0.85
    var topP = 0.95
    var topK = 64
    var context = 8192
    var maxTokens = 1024
}
struct ModelList: Decodable {
    struct Entry: Decodable { let name: String }
    let models: [Entry]
}
struct Chunk: Decodable {
    struct Reply: Decodable { let content: String? }
    let response: String?
    let message: Reply?
    let error: String?
    let done: Bool?
    let eval_count: Int?
    let eval_duration: Double?
}

@MainActor final class ChatStore: ObservableObject {
    @Published var chats: [Conversation] = [Conversation()]
    @Published var selected: UUID
    @Published var prefs = Preferences() { didSet { persist() } }
    @Published var models: [String] = []
    @Published var generating = false
    @Published var status = ""
    @Published var rate: Double?
    @Published var lastPrompt = ""
    private var job: Task<Void, Never>?
    private var generationID: UUID?
    private let defaults = UserDefaults.standard
    private let file: URL

    init() {
        selected = chats[0].id
        file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("lan-chats.json")
        if let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode([Conversation].self, from: data), !saved.isEmpty { chats = saved }
        if let id = defaults.string(forKey: "selected"), let uuid = UUID(uuidString: id), chats.contains(where: { $0.id == uuid }) { selected = uuid } else { selected = chats[0].id }
        if let data = defaults.data(forKey: "lan-prefs"), let saved = try? JSONDecoder().decode(Preferences.self, from: data) { prefs = saved }
    }
    var messages: [Message] { chats.first(where: { $0.id == selected })?.messages ?? [] }
    func persist() {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(chats).write(to: file, options: .atomic)
        } catch { status = "Could not save conversations: \(error.localizedDescription)" }
        defaults.set(try? JSONEncoder().encode(prefs), forKey: "lan-prefs")
        defaults.set(selected.uuidString, forKey: "selected")
    }
    func newChat() { stop(); let c = Conversation(); chats.insert(c, at: 0); selected = c.id; status = ""; persist() }
    func select(_ id: UUID) { stop(); selected = id; status = ""; persist() }
    func remove(_ id: UUID) {
        if id == selected { stop() }
        chats.removeAll { $0.id == id }
        if chats.isEmpty { chats = [Conversation()] }
        if !chats.contains(where: { $0.id == selected }) { selected = chats[0].id }
        persist()
    }
    func endpoint(_ path: String) throws -> URL {
        let s = prefs.server.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let u = URL(string: s + path), let scheme = u.scheme, ["http", "https"].contains(scheme), u.host != nil else {
            throw NSError(domain: "Connection", code: 1, userInfo: [NSLocalizedDescriptionKey: "Enter your Ollama server address in Settings."])
        }
        return u
    }
    func refreshModels() async {
        do {
            let (data, response) = try await URLSession.shared.data(from: endpoint("/api/tags"))
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            models = try JSONDecoder().decode(ModelList.self, from: data).models.map(\.name)
            status = "Connected · \(models.count) models"
        } catch { status = error.localizedDescription }
    }
    func send(_ text: String) {
        guard !generating, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let i = chats.firstIndex(where: { $0.id == selected }) else { return }
        chats[i].messages.append(Message(role: "user", text: text))
        persist()
        generate()
    }
    func regenerate() {
        guard !generating, let i = chats.firstIndex(where: { $0.id == selected }), !chats[i].messages.isEmpty else { return }
        if chats[i].messages.last?.role == "assistant" { chats[i].messages.removeLast() }
        guard chats[i].messages.last?.role == "user" else { return }
        generate()
    }
    func stop() {
        generationID = nil
        job?.cancel(); job = nil; generating = false
        persist()
    }
    private func generate() {
        guard let i = chats.firstIndex(where: { $0.id == selected }) else { return }
        let config = prefs
        let history = chats[i].messages
        let conversationID = selected
        let reply = Message(role: "assistant", text: "")
        let token = UUID()
        generationID = token
        generating = true; status = ""; rate = nil
        chats[i].messages.append(reply)
        let options: [String: Any] = ["temperature": config.temperature, "top_p": config.topP, "top_k": config.topK, "num_ctx": config.context, "num_predict": config.maxTokens]
        var requestBody: [String: Any] = ["model": config.model, "stream": true, "options": options]
        let path: String
        // Preserve complete turns where possible; character budget is an estimate, not a tokenizer.
        var recent = history
        let budget = config.context * 2
        while recent.count > 1 && recent.reduce(0, { $0 + $1.text.utf8.count + 20 }) > budget {
            recent.removeFirst()
            if recent.first?.role == "assistant" && recent.count > 1 { recent.removeFirst() }
        }
        if config.mode == "Chat" {
            path = "/api/chat"
            let turns = recent.map { ["role": $0.role, "content": $0.text] }
            requestBody["messages"] = turns
            lastPrompt = (try? String(data: JSONSerialization.data(withJSONObject: turns, options: [.prettyPrinted, .sortedKeys]), encoding: .utf8)) ?? ""
        } else {
            path = "/api/generate"
            let prompt = config.mode == "Completion" ? (recent.last?.text ?? "") : recent.map { ($0.role == "user" ? "Human: " : "AI: ") + $0.text }.joined(separator: "\n\n") + "\n\nAI:"
            requestBody["prompt"] = prompt
            requestBody["raw"] = true
            if config.mode == "Dialogue" {
                var opts = options
                opts["stop"] = ["\nHuman:", "\n\nHuman:"]
                requestBody["options"] = opts
            }
            lastPrompt = prompt
        }
        if recent.count < history.count && config.mode != "Completion" { status = "Older turns omitted to fit context." }
        persist()
        job = Task {
            defer {
                if generationID == token { generating = false; generationID = nil; job = nil; persist() }
            }
            do {
                var req = URLRequest(url: try endpoint(path), timeoutInterval: 600)
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try JSONSerialization.data(withJSONObject: requestBody)
                let (bytes, response) = try await URLSession.shared.bytes(for: req)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                    throw NSError(domain: "Ollama", code: 2, userInfo: [NSLocalizedDescriptionKey: "Ollama returned HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0). Check the address and model."])
                }
                var completed = false
                for try await line in bytes.lines {
                    try Task.checkCancellation()
                    guard generationID == token else { return }
                    if line.isEmpty { continue }
                    let chunk = try JSONDecoder().decode(Chunk.self, from: Data(line.utf8))
                    if let error = chunk.error { throw NSError(domain: "Ollama", code: 3, userInfo: [NSLocalizedDescriptionKey: error]) }
                    if let part = chunk.response ?? chunk.message?.content, let ci = chats.firstIndex(where: { $0.id == conversationID }), let mi = chats[ci].messages.firstIndex(where: { $0.id == reply.id }) {
                        chats[ci].messages[mi].text += part
                    }
                    if let n = chunk.eval_count, let d = chunk.eval_duration, d > 0 { rate = Double(n) / (d / 1_000_000_000) }
                    if chunk.done == true { completed = true; break }
                }
                if !completed { status = "Stream ended before completion." }
            } catch is CancellationError {
            } catch {
                if generationID == token { status = error.localizedDescription }
            }
        }
    }
}

@main struct LANChatApp: App {
    @StateObject private var store = ChatStore()
    var body: some Scene { WindowGroup { ChatScreen(store: store).preferredColorScheme(.dark) } }
}

struct ChatScreen: View {
    @ObservedObject var store: ChatStore
    @State private var input = ""
    @State private var showHistory = false
    @State private var showSettings = false
    @State private var showPrompt = false
    @FocusState private var focused: Bool
    private let background = Color(red: 0.09, green: 0.09, blue: 0.09)
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button { showHistory = true } label: { Image(systemName: "sidebar.left").font(.title2) }
                    .accessibilityLabel("Chat history")
                Spacer()
                Button { showSettings = true } label: {
                    VStack(spacing: 3) {
                        HStack(spacing: 5) { Text("Nyerah").font(.headline); Image(systemName: "chevron.down").font(.caption2) }
                        Text(store.prefs.model).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
                Button { store.newChat(); input = "" } label: { Image(systemName: "square.and.pencil").font(.title2) }.accessibilityLabel("New chat")
            }.padding(.horizontal, 20).padding(.vertical, 12)
            Divider().opacity(0.35)
            if store.messages.isEmpty {
                Spacer()
                Image(systemName: "sparkle").font(.system(size: 37, weight: .light)).foregroundStyle(.secondary)
                Text("What’s on your mind?").font(.title2.weight(.semibold)).padding(.top, 12)
                Spacer()
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 25) {
                            ForEach(store.messages) { message in
                                if message.role == "user" {
                                    HStack { Spacer(minLength: 36); Text(message.text).textSelection(.enabled).padding(.horizontal, 16).padding(.vertical, 12).background(Color.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 23)) }
                                } else {
                                    VStack(alignment: .leading, spacing: 10) {
                                        if message.text.isEmpty {
                                            if store.generating { ProgressView() } else { Text("No response").foregroundStyle(.secondary) }
                                        } else { Text(markdown(message.text)).textSelection(.enabled).lineSpacing(4).frame(maxWidth: .infinity, alignment: .leading) }
                                        if !store.generating || message.id != store.messages.last?.id {
                                            HStack(spacing: 20) {
                                                Button { UIPasteboard.general.string = message.text } label: { Image(systemName: "document.on.document") }.accessibilityLabel("Copy response")
                                                if message.id == store.messages.last?.id {
                                                    Button { store.regenerate() } label: { Image(systemName: "arrow.clockwise") }.accessibilityLabel("Regenerate")
                                                }
                                                Button { showPrompt = true } label: { Image(systemName: "text.magnifyingglass") }.accessibilityLabel("Inspect latest prompt")
                                            }.font(.subheadline).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                            Color.clear.frame(height: 1).id("bottom")
                        }.padding(20)
                    }.scrollDismissesKeyboard(.interactively)
                        .onChange(of: store.messages.last?.text) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
                        .onChange(of: store.selected) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
                        .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
                }
            }
            if !store.status.isEmpty { Text(store.status).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 20).padding(.bottom, 6) }
            if let rate = store.rate { Text(String(format: "%.1f tokens/s", rate)).font(.caption2).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .trailing).padding(.horizontal, 22) }
            VStack(alignment: .leading, spacing: 8) {
                TextField("Message", text: $input, axis: .vertical).lineLimit(1...6).focused($focused).padding(.horizontal, 7)
                HStack {
                    Button { showSettings = true } label: { Image(systemName: "slider.horizontal.3").font(.title3).padding(7) }.accessibilityLabel("Settings")
                    Text(store.prefs.mode).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        if store.generating { store.stop() } else { let value = input; input = ""; focused = false; store.send(value) }
                    } label: {
                        Image(systemName: store.generating ? "stop.fill" : "arrow.up").font(.system(size: 18, weight: .bold)).frame(width: 36, height: 36)
                            .background(.white, in: Circle()).foregroundStyle(.black)
                    }.disabled(!store.generating && input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .opacity(!store.generating && input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.45 : 1)
                }
            }.padding(12).background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 28)).overlay(RoundedRectangle(cornerRadius: 28).stroke(.white.opacity(0.09))).padding(.horizontal, 12).padding(.bottom, 7)
            Text("Local inference · Private conversations").font(.caption2).foregroundStyle(.secondary).padding(.bottom, 5)
        }
        .foregroundStyle(.white).background(background).tint(.white)
        .sheet(isPresented: $showHistory) { history }
        .sheet(isPresented: $showSettings) { settings }
        .sheet(isPresented: $showPrompt) {
            NavigationStack {
                ScrollView { Text(store.lastPrompt.isEmpty ? "No request sent yet." : store.lastPrompt).font(.system(.footnote, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding() }
                    .navigationTitle("Latest request").navigationBarTitleDisplayMode(.inline).toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showPrompt = false } } }
            }
        }
        .task { if store.prefs.server.isEmpty { showSettings = true } else { await store.refreshModels() } }
    }
    private func markdown(_ value: String) -> AttributedString {
        (try? AttributedString(markdown: value, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(value)
    }
    private var history: some View {
        NavigationStack {
            List {
                Button { store.newChat(); showHistory = false } label: { Label("New chat", systemImage: "square.and.pencil") }
                ForEach(store.chats) { chat in
                    Button { store.select(chat.id); showHistory = false } label: {
                        HStack { Text(chat.title).lineLimit(2); Spacer(); if chat.id == store.selected { Image(systemName: "checkmark") } }
                    }.swipeActions { Button(role: .destructive) { store.remove(chat.id) } label: { Label("Delete", systemImage: "trash") } }
                }
            }.navigationTitle("Chats").toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showHistory = false } } }
        }
    }
    private var settings: some View {
        NavigationStack {
            Form {
                Section("Ollama connection") {
                    TextField("http://192.168.x.x:11434", text: $store.prefs.server).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("Connect and discover models") { Task { await store.refreshModels() } }
                    if !store.status.isEmpty { Text(store.status).font(.caption).foregroundStyle(.secondary) }
                    if !store.models.isEmpty {
                        Picker("Model", selection: $store.prefs.model) {
                            ForEach(Array(Set(store.models + [store.prefs.model])).sorted(), id: \.self) { Text($0).tag($0) }
                        }
                    } else { TextField("Model identifier", text: $store.prefs.model).textInputAutocapitalization(.never).autocorrectionDisabled() }
                }
                Section("Conversation") {
                    Picker("Mode", selection: $store.prefs.mode) { ForEach(["Dialogue", "Completion", "Chat"], id: \.self) { Text($0) } }
                    Text("Dialogue formats turns without a system prompt. Completion sends only the latest input. Chat uses the model’s built-in template.").font(.caption).foregroundStyle(.secondary)
                    Button("Inspect latest request") { showSettings = false; Task { try? await Task.sleep(nanoseconds: 350_000_000); showPrompt = true } }
                }
                Section("Generation") {
                    Text(String(format: "Temperature %.2f", store.prefs.temperature))
                    Slider(value: $store.prefs.temperature, in: 0...1.5, step: 0.05)
                    Text(String(format: "Top P %.2f", store.prefs.topP))
                    Slider(value: $store.prefs.topP, in: 0.1...1, step: 0.05)
                    Stepper("Top K: \(store.prefs.topK)", value: $store.prefs.topK, in: 1...128)
                    Picker("Context", selection: $store.prefs.context) { ForEach([2048, 4096, 8192, 16384, 32768], id: \.self) { Text("\($0) tokens") } }
                    Picker("Response limit", selection: $store.prefs.maxTokens) { ForEach([256, 512, 1024, 2048, 4096], id: \.self) { Text("\($0) tokens") } }
                }
            }.navigationTitle("Settings").navigationBarTitleDisplayMode(.inline).toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showSettings = false } } }
        }.disabled(store.generating)
    }
}
