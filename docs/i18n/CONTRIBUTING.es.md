# Contribuir a KeeForge

<a href="../../CONTRIBUTING.md">English</a> | <a href="CONTRIBUTING.de.md">Deutsch</a> | <a href="CONTRIBUTING.fr.md">Français</a> | Español | <a href="CONTRIBUTING.zh-Hans.md">简体中文</a> | <a href="CONTRIBUTING.zh-Hant.md">繁體中文</a> | <a href="CONTRIBUTING.ja.md">日本語</a> | <a href="CONTRIBUTING.it.md">Italiano</a> | <a href="CONTRIBUTING.ru.md">Русский</a>

Gracias por ayudar a mejorar KeeForge.

## Antes de empezar

- Para un cambio importante, abre primero una incidencia para que el alcance y el enfoque puedan discutirse.
- Lee [`AGENTS.md`](../../AGENTS.md) y después el `README.md` local de la carpeta más cercana al código que planeas cambiar.
- Mantén los cambios acotados. Los cambios sensibles en materia de seguridad en el analizador, el escritor, la criptografía, el manejo de secretos y las rutas de guardado requieren pruebas específicas.
- Si cambias los mensajes que intercambian la extensión del navegador, su host de mensajería nativa y la app para Mac, actualiza [`docs/browser-bridge-protocol.md`](../../docs/browser-bridge-protocol.md) en el mismo commit. Si cambias qué orígenes se aceptan o qué entradas coinciden con un sitio, actualiza también los fixtures de conformidad de [`TestFixtures/browser-bridge/`](../../TestFixtures/browser-bridge/).

## Requisitos

- iOS 18+ y macOS 15+
- Xcode 26+
- [XcodeGen](https://github.com/yonaskolb/XcodeGen)
- Swift 6 con concurrencia estricta
- Dependencias de Swift Package: [argon2](https://github.com/P-H-C/phc-winner-argon2), [SwiftyDropbox](https://github.com/dropbox/SwiftyDropbox), [Microsoft Authentication Library](https://github.com/AzureAD/microsoft-authentication-library-for-objc), [swift-psl](https://github.com/ameshkov/swift-psl), [YubiKit](https://github.com/Yubico/yubikit-swift), y el paquete [KeeForgeTwofish](../../Vendor/KeeForgeTwofish) incluido en el repositorio
- Solo para la extensión del navegador en `BrowserExtension/`: Node.js con X25519 en WebCrypto, Python 3 para empaquetar, y Chrome y Firefox para las comprobaciones en navegadores reales; ningún paquete npm

## Compilar desde el código fuente

```bash
cp BuildConfig.local.example.xcconfig BuildConfig.local.xcconfig
# Completa DROPBOX_APP_KEY y ONEDRIVE_CLIENT_ID para compilaciones con proveedores habilitados.
xcodegen generate
open KeeForge.xcodeproj
```

Para iPhone y iPad, selecciona un simulador o dispositivo con iOS 18+ y ejecuta el esquema `KeeForge`. Para Mac, ejecuta `KeeForgeMac` en macOS 15 o posterior.

Para la verificación desde la línea de comandos, prefiere el subconjunto de pruebas más pequeño y relevante:

```bash
xcodebuild test -project KeeForge.xcodeproj -scheme KeeForge \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  -only-testing:KeeForgeTests/DatabaseViewModelTests -quiet

xcodebuild test -project KeeForge.xcodeproj -scheme KeeForgeMac \
  -destination 'platform=macOS' \
  -only-testing:KeeForgeMacTests/DatabaseViewModelTests -quiet
```

La extensión del navegador para Mac en `BrowserExtension/` es JavaScript puro, sin paquetes. `tools/ci.sh` ejecuta todas sus comprobaciones, también en Chrome y Firefox reales; sus pruebas de Node por sí solas son el subconjunto rápido:

```bash
BrowserExtension/tools/ci.sh
cd BrowserExtension && node --test
```

[`BrowserExtension/README.md`](../../BrowserExtension/README.md) explica cómo cargarla en un navegador y qué cubre cada comprobación.

## Flujo de trabajo de desarrollo

1. Haz un fork del repositorio y crea una rama temática a partir de `main`.
2. Haz el cambio coherente más pequeño que resuelva el problema.
3. Añade o actualiza pruebas, usando el target de pruebas más pequeño relevante y `-only-testing:`.
4. Añade bajo `## Unreleased` en [`CHANGELOG.md`](../../CHANGELOG.md) las notas de funciones y correcciones relevantes para los usuarios de todas las plataformas.
5. Abre una pull request describiendo el cambio de comportamiento y cómo se verificó.

Un mantenedor revisa cada pull request antes de fusionarla. KeeForge usa squash merges, así que mantén la pull request acotada y dale un título claro.

### Qué rama utilizar como destino

Usa `main` como destino por defecto para todo.

Cuando se está preparando una versión, también existe una rama `release/{major}.{minor}` activa
en pruebas en TestFlight. Dirígete a esa rama solo si un mantenedor te lo pide: está reservada
para correcciones de errores encontrados en el candidato de versión, y cada commit que llega ahí
obliga a una nueva compilación y reinicia la ventana de pruebas. Los mantenedores trasladan esas
correcciones a `main` por separado; no abras el mismo cambio contra ambas ramas.

Tres comprobaciones de estado deben pasar antes de que una pull request pueda fusionarse:

- **unit-tests** — ejecuta la batería de pruebas unitarias `KeeForgeTests` en un simulador de iOS mediante GitHub Actions.
- **macos-unit-tests** — ejecuta las pruebas unitarias compartidas como `KeeForgeMacTests` en macOS.
- **DCO** — verifica que cada commit esté firmado (consulta más abajo).

Las pull requests también ejecutan la comprobación **browser-extension**, `BrowserExtension/tools/ci.sh` frente a un sustituto de la app para Mac; todavía no es obligatoria.

## Developer Certificate of Origin

KeeForge usa el [Developer Certificate of Origin 1.1](https://developercertificate.org/) (DCO). Al firmar un commit, certificas que tienes el derecho de enviar la contribución bajo la licencia de código abierto de este repositorio.

Firma cada commit con la opción `-s` de Git:

```bash
git commit -s -m "fix: describe the change"
```

Esto añade al mensaje del commit un trailer como este:

```text
Signed-off-by: Tu nombre <tu.email@example.com>
```

La firma es una certificación, no una firma criptográfica; `git commit -s` es distinto de `git commit -S`.

Si ya existen commits sin firmar, añádela mientras haces rebase sobre la rama `main` actual:

```bash
git fetch origin
git rebase --signoff origin/main
```

Como el rebase reescribe el historial de commits, actualiza después la rama del contribuidor con `git push --force-with-lease` cuando sea necesario.

## Licencia

Al enviar una contribución, aceptas que se licencie bajo los mismos términos de la GNU GPL que cubren este repositorio. También declaras que creaste la contribución o que, de otro modo, tienes el derecho de enviarla bajo esos términos.

No envíes código copiado de una fuente incompatible. Señala en la pull request cualquier código de terceros, recursos generados, u otro material con requisitos de licencia o atribución independientes.

---

El resto de la documentación para desarrolladores — [`AGENTS.md`](../../AGENTS.md) y los `README.md` locales de cada carpeta — se mantiene solo en inglés. En caso de duda, prevalece la [versión en inglés de este documento](../../CONTRIBUTING.md).
