import Config

# MCP server port (CLI --port overrides this)
# config :device_mcp, :port, 13000

# UART connection (CLI args override these)
# config :device_mcp, :connection,
#   type: :uart,
#   port: "/dev/ttyUSB0",
#   speed: 115_200

# SSH connection (CLI args override these)
# config :device_mcp, :connection,
#   type: :ssh,
#   host: "device.local",
#   user: "root",
#   port: 22

config :bun, :version, "1.3.0"
