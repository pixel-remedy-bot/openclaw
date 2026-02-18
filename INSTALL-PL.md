# 🦞 OpenClaw - Instalacja z Kimi K2.5

## Wymagania wstępne

- **Node.js ≥22.12.0** - [Pobierz z nodejs.org](https://nodejs.org/)
- **pnpm** - Menedżer pakietów (zostanie zainstalowany automatycznie)

## Instalacja

1. **Zainstaluj Node.js** (wersja ≥22.12.0)
2. **Uruchom skrypt instalacyjny:**
   ```bash
   cd openclaw-main
   ./install.sh
   ```

## Konfiguracja dla Kimi K2.5

### 1. Uzyskaj API Key
- Przejdź na [Moonshot Platform](https://platform.moonshot.ai/)
- Zarejestruj konto i uzyskaj API key

### 2. Skonfiguruj OpenClaw
Edytuj plik `openclaw-config.json` i podmień `"sk-twój-api-key-tutaj"` na swój prawdziwy API key:

```json
{
  "env": {
    "MOONSHOT_API_KEY": "sk-twój-rzeczywisty-api-key"
  }
}
```

### 3. Uruchom onboarding
```bash
openclaw onboard --config openclaw-config.json
```

Lub użyj kreatora:
```bash
openclaw onboard --auth-choice moonshot-api-key
```

## Pierwsze uruchomienie

Po konfiguracji uruchom gateway:
```bash
openclaw gateway --port 18789 --verbose
```

Wyślij wiadomość testową:
```bash
openclaw message send --to +48123456789 --message "Cześć Kimi!"
```

## Możliwości Kimi K2.5 w OpenClaw

- **Multimodalne przetwarzanie** - tekst i obrazy
- **Agenci** - do 100 sub-agentów działających równolegle
- **Kodowanie z wizją** - generowanie kodu z obrazów/wideo
- **Duże okno kontekstu** - 256,000 tokenów
- **Szybkie odpowiedzi** - optymalizowane dla wydajności

## Problemy?

Jeśli napotkasz problemy:
1. Sprawdź wersję Node.js: `node --version`
2. Uruchom diagnostykę: `openclaw doctor`
3. Sprawdź logi: `openclaw gateway --verbose`

## Dokumentacja
- [Oficjalna dokumentacja OpenClaw](https://docs.openclaw.ai/)
- [Moonshot Kimi K2.5](https://www.kimi.com/ai-models/kimi-k2-5)