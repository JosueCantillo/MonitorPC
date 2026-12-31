# MonitorPC

Monitor de rendimiento, optimizador, limpiador inteligente, desinstalador y **Modo Juego** portable para **Windows 10 / 11** en un solo ejecutable nativo (`MonitorPC.exe`).

## Descarga rápida

Descarga la última versión de **`MonitorPC.exe`** desde la pestaña **[Releases](https://github.com/JosueCantillo/MonitorPC/releases/latest)** y ejecútalo directamente (no requiere instalación).

## Funciones principales

- **Monitor en tiempo real:** CPU, RAM, disco, red (Wi-Fi / Ethernet), batería y procesos activos ordenables con cierre seguro (procesos críticos de Windows y drivers protegidos).
- **Optimización y limpieza:** modos de energía de Windows, gestor de apps de inicio, cierre rápido de apps en segundo plano, mapa interactivo de espacio en disco (multi-unidad) y limpieza de cachés/restos (siempre a la Papelera).
- **Pruebas de red en vivo:** ping continuo (router, Cloudflare, Google) y test de velocidad real con promedios y gráficas, además de cambio rápido de DNS y reinicio de adaptador.
- **Desinstalador inteligente:** detección de programas con peso real y **Top 3 poco usados o sin uso**.
- **Modo Juego estilo consola:** biblioteca visual con portadas (Steam, Epic, Riot, Minecraft, BlueStacks y juegos personalizados), optimización automática y cierre/reapertura automática del monitor al terminar la partida.
- **Ventana nativa WebView2 y actualizaciones automáticas:** diseño minimalista mate (modo oscuro y claro), totalmente responsive, 100 % funcional sin internet y con comprobación e instalación automática de nuevas versiones desde GitHub Releases.

## Compilar desde el código fuente

Solo necesitas Windows 10/11 (incluye `.NET Framework 4.x` y `csc.exe` de fábrica):

```bat
compilar.bat
```

Esto compila `dist\MonitorPC.exe` y actualiza la copia en tu escritorio.

## Publicar una nueva versión

1. Sube la versión (`APP_VERSION` / `AssemblyVersion`) en `Launcher.cs` y `$AppVersion` en `server.ps1`.
2. Ejecuta `compilar.bat`.
3. Ejecuta `publicar-release.ps1` para hacer push y publicar automáticamente el Release en GitHub con `MonitorPC.exe` adjunto.
