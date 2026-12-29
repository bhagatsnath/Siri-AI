# Siri AI

## API keys

The iPhone and Apple Watch targets read Gemini and Tavily keys from the local
`.env` file at the project root.

1. If you don't already have a `.env`, copy the example.

   ```sh
   cp .env.example .env
   chmod 600 .env
   ```

2. Open `.env` and replace the placeholders with your keys.

   ```dotenv
   GEMINI_API_KEY=your_gemini_key
   TAVILY_API_KEY=your_tavily_key
   ```

   Use unquoted values with no spaces or `export` prefix. Leave the Tavily
   value empty to disable web search.

3. Open `Siri AI.xcodeproj` in Xcode and build the iPhone or Watch app.
   After changing keys, rebuild. If Xcode still uses the old values, close and
   reopen the project, then choose Product > Clean Build Folder and build again.

The local `.env` is ignored by Git. Keep it on your machine and commit only
`.env.example`. The keys are embedded in the built apps and can be extracted
from them. For distribution, keep provider keys on a server and have the apps
authenticate to that server. Rotate any keys previously committed to Git.
