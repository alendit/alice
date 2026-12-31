# Hosting the browser build

The game needs a static directory, not an upload service. The [workflow](../.github/workflows/web.yml) builds from source on Ubuntu with Emscripten 4.0.23. It checks the engine/module ABI, validates the WebAssembly and JavaScript files, and rejects unexpected files, directories and symlinks before upload. No game files or training data belong on the runner.

The footer shows **Build YYYYMMDDhhmm**, the UTC commit time. A rebuild of the same revision keeps its number. **Source code** links to the exact deployed commit; the runtime cache key still depends on file contents, not the clock. A source archive without Git metadata uses `SOURCE_DATE_EPOCH` or the current UTC time. Browser deployment does not create Git tags or publish binaries; [Mac releases](mac-roadmap.md#publish-a-mac-release) require an explicit tag.

## Local preview

Pushes to `main` and manual runs produce an **alice-web** artifact, retained for seven days. Pull requests build and run the same checks without publishing. To download the latest successful main build with the authenticated [GitHub CLI](https://cli.github.com/), run from the project root:

```sh
run=$(gh run list -R alendit/alice --workflow web.yml --branch main --event push \
  --status success --limit 1 --json databaseId --jq '.[0].databaseId')
gh run download "$run" -R alendit/alice --name alice-web --dir "build/preview-$run"
python3 -m http.server 8417 --bind 127.0.0.1 --directory "build/preview-$run"
```

Open <http://127.0.0.1:8417/>. This serves only the downloaded site, only on your computer. The game files stay outside that directory. Do not serve the repository root or all of `build/`.

## GitHub Pages

**A private repository does not make a personal GitHub Pages site private.** [Private Pages access control](https://docs.github.com/en/pages/getting-started-with-github-pages/changing-the-visibility-of-your-github-pages-site) requires an organization on Enterprise Cloud. For this personal repository the workflow skips the Pages package and deployment while the repository is private, even if a variable is set.

The [live game](https://alendit.github.io/alice/) deploys from `main`. To set up the same workflow for a public release:

1. Review the source, game-data boundaries, third-party notices and model redistribution terms. Make the repository public only when it is ready.
2. Under **Settings → Pages**, select **GitHub Actions** as the build source. Restrict the `github-pages` deployment environment to `main`.
3. Under **Settings → Secrets and variables → Actions → Variables**, set the repository variable `PUBLISH_PAGES` to `true`.
4. Run **Actions → WebAssembly → Run workflow** on `main`. Check the URL reported by the deploy job. Later pushes to `main` rebuild and deploy automatically.

Removing the variable stops future deployments. It does **not** take an existing site offline; use **Settings → Pages → Unpublish site** for that.

## Other static hosts

Copy only the contents of `build/web/site/`. Serve over HTTPS with `.wasm` as `application/wasm`, JavaScript as `text/javascript`, and no HTML fallback for missing files. Relative URLs work under a project subdirectory. Revalidate `index.html` on navigation; the runtime files share a build-specific query string. Deploy the files together. For a build from a published commit, pass `-DALICE_SOURCE_REVISION="$(git rev-parse HEAD)"` to CMake so the source link corresponds to the binary.

Use a trusted origin. Paths on the same origin share browser storage and permissions; a subdirectory is not a security boundary. A change of domain, protocol or port creates a separate save profile. Never put personal game files, screenshots, dumps or training samples in the web root.
