# N Stack for macOS

Drop a RAW burst or a folder into the main window on macOS 13 or later. Install Adobe DNG Converter to import NEF and other proprietary camera formats.

**Auto advice** is the starting view on a new installation. Choose a quick method check or measure candidate strengths. During strength trials, the window shows the provisional method and reference frame. The finished report adds the evidence and any recommended level or range. Save the recommended DNG, compare the suggested levels, or adjust the settings for the current burst. Open **Measurements and reasons** to inspect the trials or save a JSON report. Changing the analysis depth or HQ sharpening requires a new analysis before applying its recommendations.

**Single DNG** saves a file in **Pictures/N Stack**. **Compare levels** opens a side-by-side view of the selected range. In either mode you can choose Fast, Higher quality, Motion-safe HQ (at least two distinct Bayer frames), or Clean background (at least four). **Refine static detail** is available with ordinary or motion-protected HQ and needs three distinct Bayer frames. **Disable HQ sharpening** skips the original final frequency gain in any HQ-based method. The manual comparison range is 1–22. Level 23 in ordinary Fast or HQ single output uses an unaligned average.

**Compare algorithms** renders two results at one shared level from 1 to 22. Set the algorithm, static detail, HQ sharpening, exposure, tile size, search distance and output bit depth separately for A and B. Both results use the same Bayer RAW burst and reference frame. If one side uses Clean background, its reference selection applies to both. Choose the same algorithm on both sides to isolate a single setting. Use **Export both DNGs…** to keep the pair.

Use the mouse wheel or pinch to zoom, drag to pan both previews, and switch to **100%** to see one image pixel per display pixel. Select A or B and press **⌘S** to export. **Export all levels…** saves every completed candidate in a new folder at the chosen location. The current burst stays selected in the main window, so changing a setting and trying again does not require choosing the inputs again.

For scripts the same engine is available through the bundled CLI:

```sh
analyze="/Applications/N Stack.app/Contents/Resources/burst-analyze"
"$analyze" "/path/to/burst" --json
"$analyze" "/path/to/burst" --method motion --static-detail --levels 11-15 --no-gain --export "/path/to/output"
```

## Build and verify on macOS

Run from the repository root with Apple Command Line Tools and Python 3.9 or later. Initialize the pinned SDK with `git submodule update --init`. Use the versioned archive from the [Electron 45.6.0 release](https://github.com/electron/electron/releases/tag/v45.6.0). The packaging script verifies its SHA-256.

~~~sh
python3 electron/scripts/build-native.py
python3 electron/scripts/package-mac.py --electron-zip /path/to/electron-v45.6.0-darwin-arm64.zip --out releases/local --zip
~~~

Xcode's Metal tools can compile the kernels during packaging. With Command Line Tools, macOS compiles the same kernels on the first burst after launch.

Install the test dependencies with Node.js 20 or later.

~~~sh
npm ci --prefix electron
cd electron
npx playwright install chromium --only-shell
npm test
BURST_PHOTO_APP="../releases/local/N Stack.app" npm run test:release
~~~

The packaged tests use a hidden Electron window, temporary storage and synthetic Bayer DNGs. Set **BURST_PHOTO_TEST_NEF** to a sample path to verify Adobe input conversion and cache reuse. This test requires Adobe DNG Converter. **BURST_PHOTO_REPORT_DIR** saves test screenshots.

Run **node electron/tests/performance.mjs "/path/to/N Stack.app"** from the repository root to measure repeated 24 MP previews, four-level bursts, and warm NEF imports with a populated cache.

The default package uses an ad-hoc signature for local verification. For public macOS distribution, pass **--identity** with a Developer ID Application signing identity and submit the resulting package for Apple notarization.
