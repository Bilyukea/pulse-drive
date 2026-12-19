#!/bin/sh
# Xcode Cloud: запускается сразу после клонирования репозитория.
# Проект PulseDrive.xcodeproj не хранится в git — он генерируется XcodeGen из project.yml.
set -e
cd "$CI_PRIMARY_REPOSITORY_PATH"

# Ключи берутся из секретных переменных рабочего процесса Xcode Cloud и подставляются
# только в эту временную копию project.yml — в репозиторий они не попадают.
if [ -n "$GOOGLE_MAPS_API_KEY" ]; then
  sed -i '' "s|\$(GOOGLE_MAPS_API_KEY)|$GOOGLE_MAPS_API_KEY|" project.yml
else
  echo "warning: GOOGLE_MAPS_API_KEY не задан — навигатор Google в сборке работать не будет"
fi
if [ -n "$ANTHROPIC_API_KEY" ]; then
  sed -i '' "s|\$(ANTHROPIC_API_KEY)|$ANTHROPIC_API_KEY|" project.yml
else
  echo "warning: ANTHROPIC_API_KEY не задан — голосовые команды будут без Claude"
fi

# Облачный голос Lab (необязательно): без секрета ключ вводится в приложении.
if [ -n "$GOOGLE_CLOUD_API_KEY" ]; then
  sed -i '' "s|\$(GOOGLE_CLOUD_API_KEY)|$GOOGLE_CLOUD_API_KEY|" project.yml
fi
if [ -n "$OPENAI_API_KEY" ]; then
  sed -i '' "s|\$(OPENAI_API_KEY)|$OPENAI_API_KEY|" project.yml
fi

# Коммит сборки — для экрана разработчика Pulse Drive Lab (в рабочей цели не используется).
sed -i '' "s|\$(PD_GIT_COMMIT)|${CI_COMMIT:-unknown}|" project.yml

brew install xcodegen
xcodegen generate

# Xcode Cloud не скачивает пакеты сам: нужен Package.resolved рядом с проектом.
