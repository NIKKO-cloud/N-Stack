# N Stack for macOS

On macOS 13 or later, drag in a RAW burst or choose a folder. Select **Single DNG** or **Compare levels** and set the strength or range in the main window. Install Adobe DNG Converter for NEF and other camera RAW files. A single result is saved to **Pictures/N Stack**.

In the comparison window, choose A and B, use the wheel or pinch to zoom, and drag either picture to pan the pair. **100%** uses one display pixel per image pixel on Retina. The arrow keys and the edges of each pane browse adjacent files. **Space** switches A and B. Select the image to keep and click **Export A DNG…**, **Export B DNG…**, or press **⌘S**. Export finished candidates before closing the window.

Select **Higher quality**, then check **Disable HQ sharpening** to skip the final frequency gain in HQ. The app remembers the choice for single DNGs and all comparison levels from 1 to 22. Leaving the box unchecked applies the original HQ sharpening.

The macOS package includes a command-line advisor. From Terminal, run `"/path/to/N Stack.app/Contents/Resources/burst-analyze" "/path/to/burst"` for a measured recommendation, or append `--quick` for a method recommendation. Both check the full sensor before recommending level 23 and identify local RAW coordinates when movement rules it out. Add `--no-gain` to evaluate HQ with sharpening disabled.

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
