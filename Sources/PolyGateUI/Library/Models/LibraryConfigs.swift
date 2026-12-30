import Foundation

// MARK: - MCP 配置片段

/// 内置 MCP 服务的接入配置 JSON 片段，与目录条目一一对应；仅作为静态目录数据使用，不参与联网同步中的结构重写。
enum LibraryConfigs {
    static let github = """
    {
      "mcpServers": {
        "github": {
          "type": "http",
          "url": "https://api.githubcopilot.com/mcp/",
          "headers": {
            "Authorization": "Bearer ${GITHUB_PERSONAL_ACCESS_TOKEN}"
          }
        }
      }
    }
    """

    static let notion = """
    {
      "mcpServers": {
        "notion": {
          "type": "http",
          "url": "https://mcp.notion.com/mcp"
        }
      }
    }
    """

    static let figma = """
    {
      "mcpServers": {
        "figma": {
          "type": "http",
          "url": "https://mcp.figma.com/mcp"
        }
      }
    }
    """

    static let playwright = """
    {
      "mcpServers": {
        "playwright": {
          "command": "npx",
          "args": [
            "-y",
            "@playwright/mcp@0.0.86"
          ]
        }
      }
    }
    """

    static let filesystem = """
    {
      "mcpServers": {
        "filesystem": {
          "command": "npx",
          "args": [
            "-y",
            "@modelcontextprotocol/server-filesystem@2.6.0",
            "/Users/you/Projects"
          ]
        }
      }
    }
    """

    static let sentry = """
    {
      "mcpServers": {
        "sentry": {
          "type": "http",
          "url": "https://mcp.sentry.dev/mcp"
        }
      }
    }
    """

    static let linear = """
    {
      "mcpServers": {
        "linear": {
          "type": "http",
          "url": "https://mcp.linear.app/mcp"
        }
      }
    }
    """

    static let supabase = """
    {
      "mcpServers": {
        "supabase": {
          "type": "http",
          "url": "https://mcp.supabase.com/mcp"
        }
      }
    }
    """
}
