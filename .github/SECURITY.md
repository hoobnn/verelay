# Security Policy · 安全策略

Verelay captures app and microphone audio, stores API keys in the login keychain (or refreshes OAuth tokens from your local Google Cloud ADC file when using Vertex AI), and streams audio to your selected cloud provider (Alibaba Cloud Model Studio, Volcengine Doubao, Google Vertex AI / Gemini API, or OpenAI). Problems that could leak credentials, audio, or transcripts should be reported privately.

Verelay 会采集应用与麦克风的声音，将 API Key 保存在登录钥匙串中（选用 Vertex AI 时从本机 Google Cloud ADC 文件刷新 OAuth 令牌），并把音频发送到你选择的云端服务（阿里云百炼、火山引擎豆包、Google Vertex AI / Gemini API 或 OpenAI）。可能泄露凭据、音频或字幕内容的问题，请私下报告。

## Reporting a vulnerability · 报告漏洞

Use [**Report a vulnerability**](https://github.com/hoobnn/verelay/security/advisories/new) (GitHub private vulnerability reporting). Do not open a public issue, and never include your API key.

请通过上方链接私下提交，不要公开发 issue，也不要附上你的 API Key。

You will get a reply within 7 days. 我们会在 7 天内回复。

## Supported versions · 支持的版本

Only the [latest release](https://github.com/hoobnn/verelay/releases/latest) receives security fixes. 仅最新版本提供安全修复。
