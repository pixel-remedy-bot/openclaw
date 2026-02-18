#!/bin/bash

# OpenClaw Installation Script for Kimi K2.5

echo "🦞 OpenClaw Installation for Kimi K2.5"
echo "======================================"

# Check Node.js version
echo "Checking Node.js version..."
if ! command -v node &> /dev/null; then
    echo "❌ Node.js is not installed. Please install Node.js >=22.12.0"
    echo "   Visit: https://nodejs.org/"
    exit 1
fi

NODE_VERSION=$(node --version | sed 's/v//')
REQUIRED_VERSION="22.12.0"

if [ "$(printf '%s\n' "$REQUIRED_VERSION" "$NODE_VERSION" | sort -V | head -n1)" != "$REQUIRED_VERSION" ]; then
    echo "❌ Node.js version $NODE_VERSION is too old. Please upgrade to >=22.12.0"
    exit 1
fi

echo "✅ Node.js $NODE_VERSION is compatible"

# Check/install pnpm
echo "Checking pnpm..."
if ! command -v pnpm &> /dev/null; then
    echo "Installing pnpm..."
    npm install -g pnpm
fi

echo "✅ pnpm is available"

# Install dependencies
echo "Installing OpenClaw dependencies..."
pnpm install

# Build the project
echo "Building OpenClaw..."
pnpm build

# Install OpenClaw globally
echo "Installing OpenClaw globally..."
pnpm link --global

echo ""
echo "🎉 OpenClaw installation completed!"
echo ""
echo "Next steps:"
echo "1. Get your Moonshot API key from: https://platform.moonshot.ai/"
echo "2. Update the MOONSHOT_API_KEY in openclaw-config.json"
echo "3. Run: openclaw onboard --config openclaw-config.json"
echo ""
echo "Or run the onboarding wizard:"
echo "openclaw onboard --auth-choice moonshot-api-key"