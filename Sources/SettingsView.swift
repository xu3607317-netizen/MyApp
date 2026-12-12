import SwiftUI

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("baseURL") private var baseURL = "https://api.deepseek.com"
    @AppStorage("apiKey") private var apiKey = ""
    @AppStorage("model") private var model = "deepseek-chat"
    @AppStorage("temperature") private var temperature = 0.7
    @AppStorage("maxTokens") private var maxTokens = 0
    @AppStorage("autoContinue") private var autoContinue = true
    @AppStorage("maxContinue") private var maxContinue = 3
    @AppStorage("selfReview") private var selfReview = true
    @AppStorage("toolsEnabled") private var toolsEnabled = true
    @AppStorage("systemPrompt") private var systemPrompt =
        "你是一个专业的代码助手。回答要准确、简洁；代码使用 Markdown 代码块并标注语言。"

    var body: some View {
        NavigationView {
            Form {
                Section("快速预设") {
                    Button("DeepSeek（deepseek-chat）") { apply("https://api.deepseek.com", "deepseek-chat") }
                    Button("DeepSeek（deepseek-reasoner）") { apply("https://api.deepseek.com", "deepseek-reasoner") }
                    Button("硅基流动") { apply("https://api.siliconflow.cn/v1", "deepseek-ai/DeepSeek-V3") }
                    Button("OpenAI") { apply("https://api.openai.com/v1", "gpt-4o") }
                }
                Section("接口") {
                    TextField("Base URL", text: $baseURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    SecureField("API Key", text: $apiKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("模型名", text: $model)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section("参数") {
                    VStack(alignment: .leading) {
                        Text("Temperature：\(temperature, specifier: "%.1f")")
                        Slider(value: $temperature, in: 0...1.5, step: 0.1)
                    }
                }
                Section(header: Text("代码环境"),
                        footer: Text("开启后，AI 可以读写“仓库”里的文件，并运行 Python（内置 numpy、pandas、matplotlib 等）和 JavaScript。需要模型支持函数调用，推荐使用 deepseek-chat。仓库文件在“文件”App 的“AI Code”文件夹里也能看到。")) {
                    Toggle("启用代码环境（工具调用）", isOn: $toolsEnabled)
                }
                Section(header: Text("多轮思考"),
                        footer: Text("自动续写：回答因长度上限被截断时，自动让模型接着写。\n自检补充：回答完成后再请求一次，让模型检查遗漏并补充；没有遗漏则不显示（会多消耗一次请求）。")) {
                    TextField("max_tokens（0 = 默认；代码环境下默认 8192）", value: $maxTokens, format: .number)
                        .keyboardType(.numberPad)
                    Toggle("被截断时自动续写", isOn: $autoContinue)
                    if autoContinue {
                        Stepper("最多续写 \(maxContinue) 次", value: $maxContinue, in: 1...5)
                    }
                    Toggle("回答后自动自检补充", isOn: $selfReview)
                }
                Section("系统提示词") {
                    TextEditor(text: $systemPrompt).frame(minHeight: 100)
                }
                Section {
                    Text("请求地址 = Base URL + /chat/completions\n任何 OpenAI 兼容接口都可使用。API Key 仅保存在本机。")
                        .font(.footnote).foregroundColor(.secondary)
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
    }

    private func apply(_ url: String, _ m: String) {
        baseURL = url
        model = m
    }
}
