# Changelog

## 1.3.2

- Review the React-only useObject control flow and verify the existing SwiftUI edit and regenerate ordering through native queue tests. Expose the stable streaming transcription selector and streaming speech translation, preserve provider errors on empty results, add agent settings, preserve chat state on invalid regeneration and honor provider or callback-directed stream retry timing, and finalize realtime shutdown after transport closure. Upstream evidence reviewed against @ai-sdk/react 4.0.196, ai 7.1.1.
  Compatibility: Correctness and wire metadata update within the existing public Swift API.
