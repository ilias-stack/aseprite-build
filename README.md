# Aseprite Build (Windows x64, GitHub Actions)

Compile [Aseprite](https://github.com/aseprite/aseprite) from source for **your own personal use**, without installing Visual Studio or anything else on your PC. A free GitHub Actions Windows machine does the build, and you download a zip with `aseprite.exe` from your own **private** copy of this repository.

> **No prebuilt binaries are provided here, on purpose.** The [Aseprite EULA](https://github.com/aseprite/aseprite/blob/main/EULA.txt) lets you compile Aseprite for yourself but not redistribute the result. Each person builds their own copy in their own private repository.
>
> If you like Aseprite, please [buy it](https://www.aseprite.org/#buy). It's cheap, it gets you official builds and automatic updates, and it funds the developers.

This project is not affiliated with Aseprite or Igara Studio.

---

## What you need

- A free GitHub account.
- About 45 minutes, mostly waiting.

You don't need Visual Studio, Git or anything else on your PC.

---

## Step by step

### 1. Make your own **private** copy

> ⚠️ Don't use **Fork**. Forks of public repositories are always public, so anyone could download your build. The workflow refuses to run in a public repository.

1. Click the green **Use this template** button at the top of this page, then **Create a new repository**.
2. Give it any name, for example `aseprite-build`.
3. Select **Private**. This is important.
4. Click **Create repository**.

<details>
<summary>No "Use this template" button?</summary>

1. Click **Code**, then **Download ZIP**, and extract it on your PC.
2. Create a new **Private** repository at <https://github.com/new>. Tick **Add a README file**.
3. In the new repo, click **Add file**, then **Upload files**, and upload `build-aseprite.ps1`. Click **Commit changes**.
4. Click **Add file**, then **Create new file**. Name it exactly `.github/workflows/build-aseprite.yml`, paste in the contents of that file from the zip, and commit.

</details>

### 2. Start the build

1. In **your** private repository, open the **Actions** tab. If GitHub asks, click **I understand my workflows, go ahead and enable them**.
2. Click **Build Aseprite** in the left sidebar.
3. Click **Run workflow** on the right.
4. Enter the Aseprite version to build:
   - A release tag such as `v1.3.18.6`. The newest tags are listed on the [Aseprite releases page](https://github.com/aseprite/aseprite/releases).
   - Or `main` for the latest development code, which may be unstable.
5. Click the green **Run workflow** button.

### 3. Wait

The run takes about 30–45 minutes. Refresh the page, click the run, then click **build** to watch the live log. You can close the tab; the build keeps going on GitHub.

### 4. Download and run

1. When the run shows a green ✓, open it and scroll down to **Artifacts**.
2. Download **aseprite-&lt;version&gt;-windows-x64**. You get a zip file.
3. Extract it anywhere, for example `C:\Programs\Aseprite`. Keep the whole folder together: `aseprite.exe` needs the `data` folder next to it.
4. Run `aseprite.exe`. If Windows shows "Windows protected your PC", click **More info**, then **Run anyway**. The warning appears because your build isn't code-signed.

The artifact is deleted automatically after **7 days**, so save the zip somewhere.

### Updating to a new version

Repeat step 2 with the new version tag. Your settings live in `%APPDATA%\Aseprite` and are kept between versions.

---

## Cost

It's free for normal use. Private repositories get 2,000 free GitHub Actions minutes per month on the Free plan, and Windows minutes count double. One build uses roughly 60–90 of those minutes.

---

## Troubleshooting

| Problem | What to do |
|---|---|
| Failed at **Make sure this repository is private** | Your copy is public. Make a private one as described in step 1. |
| Failed somewhere else | Download the **build-log** artifact from the failed run. Each step prints `[STEP n]`, and the line starting with `[ERROR]` says what went wrong. |
| Version not found / clone failed | Check that the tag exists on the [Aseprite releases page](https://github.com/aseprite/aseprite/releases). It's case-sensitive and starts with `v`. |
| `VCRUNTIME140.dll` missing when starting Aseprite | Install the [Microsoft Visual C++ Redistributable (x64)](https://aka.ms/vs/17/release/vc_redist.x64.exe). |

---

## How it works

The workflow ([`.github/workflows/build-aseprite.yml`](.github/workflows/build-aseprite.yml)) runs [`build-aseprite.ps1`](build-aseprite.ps1) on GitHub's `windows-2022` machine. That machine already has Visual Studio 2022, Windows SDK 10.0.26100.0, CMake and Ninja installed. The script follows Aseprite's official [INSTALL.md](https://github.com/aseprite/aseprite/blob/main/INSTALL.md):

1. Clones `aseprite/aseprite` at the version you chose, with all submodules.
2. Downloads the matching prebuilt Skia (`Skia-Windows-Release-x64.zip`) from [aseprite/skia releases](https://github.com/aseprite/skia/releases). It reads the required Skia branch from that version's `INSTALL.md`.
3. Loads the Visual Studio 2022 x64 developer environment and makes sure MSVC is used, never MinGW. MinGW isn't supported by Aseprite.
4. Runs `cmake -G Ninja -DLAF_BACKEND=skia ...` and then `ninja aseprite`.
5. Uploads `build/bin` (without the debug `.pdb` files) as an artifact.

### Building locally instead

You can also run the script on your own Windows 10/11 x64 PC. It installs Visual Studio 2022 Build Tools, Git, CMake and Ninja with `winget`, which takes about 10 GB of disk space plus about 3 GB for the build. Open **PowerShell as Administrator** in the folder containing the script and run:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\build-aseprite.ps1 -Ref v1.3.18.6
```

The finished program will be at `C:\aseprite\build\bin\aseprite.exe`.

Options:
- `-Ref <tag>`: version to build.
- `-Clean`: wipe the build folder first.
- `-SkipPrereqs`: don't install anything.
- `-ForceSkia`: download Skia again.
