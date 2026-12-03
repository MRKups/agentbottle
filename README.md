<p align="center">
  <a href="agentbottleKit/Sources/AgentBottleRecipes/Artwork/ReadmeScreenshots/catalog.webp">
    <img src="agentbottleKit/Sources/AgentBottleRecipes/Artwork/ReadmeScreenshots/catalog.webp" alt="agentBottle Catalog with eight built-in tools and a local Qwen Code recipe" width="100%">
  </a>
</p>

<p align="center">
  <img src="agentbottleKit/Sources/AgentBottleRecipes/Artwork/Assets.xcassets/AppIcon.appiconset/app-icon-128@2x.png" alt="agentBottle app icon" width="96" height="96">
</p>

<h1 align="center">agentBottle</h1>

<p align="center">
  <b>agentBottle</b> builds on <a href="https://github.com/apple/container">Apple's <code>container</code> runtime</a> to run coding tools in their own Linux workspaces on your Mac. Choose a tool and a project folder, then open the workspace in your terminal.
</p>

## Features

| Preview | Feature |
| :---: | :--- |
| <a href="agentbottleKit/Sources/AgentBottleRecipes/Artwork/ReadmeScreenshots/recipe-detail.webp"><img src="agentbottleKit/Sources/AgentBottleRecipes/Artwork/ReadmeScreenshots/recipe-detail.webp" alt="OpenCode recipe details and the button to create a workspace" width="420"></a> | **Pick a tool**<br><br>Choose Claude Code, OpenCode, Codex CLI, or another tool from the Catalog. agentBottle installs it into a workspace. |
| <a href="agentbottleKit/Sources/AgentBottleRecipes/Artwork/ReadmeScreenshots/workspaces-dark.webp"><img src="agentbottleKit/Sources/AgentBottleRecipes/Artwork/ReadmeScreenshots/workspaces-dark.webp" alt="Four running workspaces with Agent and Shell controls" width="420"></a> | **Persistence**<br><br>Tools and files stay in the workspace between runs. |
| <a href="agentbottleKit/Sources/AgentBottleRecipes/Artwork/ReadmeScreenshots/terminal-picker.webp"><img src="agentbottleKit/Sources/AgentBottleRecipes/Artwork/ReadmeScreenshots/terminal-picker.webp" alt="Terminals page showing installed terminals and Ghostty as the default" width="420"></a> | **Use your terminal**<br><br>Open a workspace in Terminal.app, Ghostty, or another supported terminal. |

Share an individual project folder. Tools can read and change its files. A workspace can reach the internet and your local network. Tools may send prompts or data to their providers.

## Screenshots

| Build progress | Running workspace |
| :---: | :---: |
| <a href="agentbottleKit/Sources/AgentBottleRecipes/Artwork/ReadmeScreenshots/build-progress.webp"><img src="agentbottleKit/Sources/AgentBottleRecipes/Artwork/ReadmeScreenshots/build-progress.webp" alt="Build stages and live output while creating a workspace" width="420"></a> | <a href="agentbottleKit/Sources/AgentBottleRecipes/Artwork/ReadmeScreenshots/workspace-details.webp"><img src="agentbottleKit/Sources/AgentBottleRecipes/Artwork/ReadmeScreenshots/workspace-details.webp" alt="Running workspace details showing project access, resources, and terminal settings" width="420"></a> |

| Light and Frosted | Light and Solid |
| :---: | :---: |
| <a href="agentbottleKit/Sources/AgentBottleRecipes/Artwork/ReadmeScreenshots/workspaces-light-frosted.webp"><img src="agentbottleKit/Sources/AgentBottleRecipes/Artwork/ReadmeScreenshots/workspaces-light-frosted.webp" alt="The workspace list in Light appearance with Frosted transparency" width="420"></a> | <a href="agentbottleKit/Sources/AgentBottleRecipes/Artwork/ReadmeScreenshots/settings-light-solid.webp"><img src="agentbottleKit/Sources/AgentBottleRecipes/Artwork/ReadmeScreenshots/settings-light-solid.webp" alt="Settings showing Light appearance, Solid transparency, and Check for Updates" width="420"></a> |

## Requirements

- macOS 27.0 or later on Apple Silicon
- Apple's [`container` runtime](https://github.com/apple/container/releases/latest) 1.7.0 or later
- Xcode 27.2 to build from source

## Get started

1. Install Apple's `container` runtime.
2. Open [`agentbottle.xcodeproj`](agentbottle.xcodeproj) in Xcode. Select **agentbottle → My Mac**, press **Run**, and follow any prompts on the **System** screen.
3. Open **Catalog**, choose a tool and a project folder, and create a workspace.

Stop the workspace to end all its sessions. Closing the terminal may leave a tool running.

Each new workspace runs its installer before sharing the project folder. Built-in recipes download tools from their upstream sources, so the installed version can change over time.

To install your own tool, choose **Add Recipe…** in the Catalog toolbar. Edit the starter script or import a Bash script you trust, then choose **Save Recipe**.

## License

The code and README are released under the [MIT License](LICENSE). Third-party logos belong to their respective owners.
