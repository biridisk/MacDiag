<p align="center"><img src="docs/icono.png" width="128" alt=""></p>
<h1 align="center">MacDiag</h1>
<p align="center">Estado en vivo y pruebas de hardware para Mac con Apple Silicon.<br>
<a href="README.en.md">English</a> · <a href="CHANGELOG.md">Cambios</a></p>

## Descargas
| Archivo | Qué es |
|---|---|
| 💿 **[MacDiag.dmg](../../releases/latest/download/MacDiag.dmg)** | La app, lista para instalar |
| 📦 [Código fuente (zip)](../../archive/refs/heads/main.zip) | Todo el código de la app |
| 📦 [Código fuente (tar.gz)](../../archive/refs/heads/main.tar.gz) | Todo el código de la app |

![Estado](docs/estado.png)

## Qué hace
- **Estado**: CPU, GPU, Neural Engine, memoria, potencia, batería, SSD y red en vivo. También las apps que más memoria
  ocupan y, con la barra de menús activa, cuáles no paran de crecer.
- **Pruebas**: estabilidad, estrés de CPU y GPU, memoria, Neural Engine y SSD. Comprueban los resultados y cuentan errores.
- **Resultados**: historial por tipo de prueba, con gráficas.
- **Barra de menús**: lo principal siempre a la vista, con un panel en vivo.

## Barra de menús y panel
La barra enseña memoria, CPU, GPU y batería. Al pulsarla se abre el panel, con el resto de lecturas.

<p align="center"><img src="docs/panel.png" width="480" alt="Barra de menús con el panel abierto"></p>

## Tiempo real con bajo consumo
- **Una lectura por segundo** de CPU, GPU, memoria, SSD y red, y cada dos segundos de la batería.
- **Solo cuando hace falta**: la ventana deja de leer si no está a la vista, y la barra, si la pantalla está apagada,
  salvo la memoria por app, que mide cada 10 minutos.
- **Un solo redibujado por segundo**: la barra y el panel comparten las mismas lecturas, y la barra no se redibuja si nada cambia.
- **Ligera**: medido en un MacBook Air M4, la barra usa en torno al 1 % de un núcleo (el 4 % con el panel abierto) y unos 70 MB
  de memoria.

## Pruebas
![Pruebas](docs/pruebas.png)

## Resultados
Cada prueba queda guardada, con su veredicto, la temperatura y la potencia en el tiempo y las medias de cada paso.
Este es un ejemplo real: 11 minutos y medio de estrés en un MacBook Air M4.

![Resultados](docs/resultados.png)

## Informe
Reúne todas las pruebas guardadas, la batería, el SSD y el registro del sistema, y valora cada punto. Al pulsar uno se ven
los datos en que se basa. Se guarda también en Markdown y JSON. Tarda unos 35 segundos y no carga el Mac.

![Informe](docs/informe.png)

## Antes de probar
- Las pruebas calientan el Mac. Piden el cargador y la batería al 50 % o más, y **se paran solas** si se calienta
  demasiado, si se pierde la lectura de temperatura o si desconectas el cargador.
- La del SSD escribe 1 GB, lo relee y lo borra.
- La de estrés pide la contraseña de administrador para leer la potencia con `powermetrics`.
- Es una herramienta de aficionado: no sustituye al diagnóstico de Apple.

## Compatibilidad
**macOS 14 o posterior** y **Apple Silicon**. La app está en castellano. Solo se ha probado en un MacBook Air M4 con
macOS 15. En otros chips puede faltar algún dato; las temperaturas por núcleo, y su límite de 115 °C, solo existen en el M4.
Parte de las lecturas usa interfaces privadas de macOS (IOReport, SMC), que Apple puede cambiar.

## Instalar
1. Descarga [MacDiag.dmg](../../releases/latest/download/MacDiag.dmg) y arrastra MacDiag a Aplicaciones.
2. La app no está notarizada por Apple, así que la primera vez macOS la bloquea. Ábrela, cierra el aviso y pulsa
   **Abrir igualmente** en Ajustes del Sistema → Privacidad y seguridad.
3. Opcional, para la salud del SSD: `brew install smartmontools`.

## Datos
Todo se queda en tu Mac, en `~/Library/Application Support/MacDiag`. La app no envía nada.

## Desde la terminal
```sh
/Applications/MacDiag.app/Contents/MacOS/MacDiag --help
/Applications/MacDiag.app/Contents/MacOS/MacDiag --informe
```

## Compilar
Con Xcode o sus herramientas de línea de órdenes (Swift 5.9 o posterior):
```sh
./compilar.sh --sin-instalar   # deja la app en .build/MacDiag.app
./compilar.sh                  # además, la instala en /Applications
```

## Licencia
[PolyForm Noncommercial 1.0.0](LICENSE): puedes usarla, estudiarla, modificarla y compartirla para fines **no
comerciales**. Para cualquier uso comercial hace falta permiso previo: pídelo abriendo una [incidencia](../../issues).
