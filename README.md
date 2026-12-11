# proxmox-vm-deployer

Instalador interactivo para desplegar VMs en **Proxmox VE** a partir de imágenes
cloud (`cloud-init`). Pensado para funcionar en **cualquier nodo Proxmox** —
standalone o cluster — sin hardcodear nada del hardware ni de la red del nodo
donde se probó.

Soporta **Debian 12/13** y **Ubuntu 20.04/22.04/24.04** (imágenes oficiales
genericcloud / cloud images, verificadas por checksum).

---

## ⚡ Quick install (one-liner)

Desde la consola del nodo Proxmox (como `root`):

```bash
curl -fsSL https://raw.githubusercontent.com/mtandazo35/proxmox-vm-deployer/estable/deploy-vm.sh -o /root/deploy-vm.sh && chmod +x /root/deploy-vm.sh && /root/deploy-vm.sh
```

Descarga la última versión a `/root/deploy-vm.sh`, la hace ejecutable y arranca
el asistente. Deja el script en `/root/` para reutilizarlo (`/root/deploy-vm.sh`).

> El asistente es **interactivo**, así que no uses `curl ... | bash`: el pipe
> ocupa `stdin` y los menús (`read`) dejan de leer el teclado. Descarga primero
> (como arriba) o, si prefieres no dejar copia en disco, usa sustitución de
> proceso, que conserva `stdin` como la terminal:
>
> ```bash
> bash <(curl -fsSL https://raw.githubusercontent.com/mtandazo35/proxmox-vm-deployer/estable/deploy-vm.sh)
> ```

---

## Qué hace, paso a paso

El asistente (`deploy-vm.sh`) recorre estas fases:

1. **Selección de SO y descarga** — elige Debian 12/13 o Ubuntu 20.04/22.04/24.04.
   La imagen oficial se descarga a `/var/lib/vz/template/iso/` (a un archivo
   `.part` que solo se renombra al completarse, para que una descarga
   interrumpida jamás quede en caché como imagen "válida") y se **verifica
   contra el checksum oficial** del upstream (SHA512 Debian / SHA256 Ubuntu).
   La caché está **indexada por build** (ver abajo), así que una imagen ya
   descargada no se vuelve a bajar nunca. Si una descarga fresca no matchea el
   checksum, se aborta (posible corrupción o alteración). También se lee el
   **tamaño virtual** de la imagen con `qemu-img info` — ese es el disco mínimo
   aceptado después (un `qm resize` nunca puede encoger).
2. **Detección de CPU** — `cpu=host` si el nodo es standalone (máximo
   rendimiento); `x86-64-v2-AES` si existe `/etc/pve/corosync.conf` (cluster),
   para no romper la migración en vivo entre nodos con CPUs distintas.
3. **Storage del disco** — lista solo los storages de imágenes activos del
   nodo, con espacio libre. Detecta si el medio es SSD/NVMe para añadir `ssd=1`
   (ver "Detección genérica" abajo).
4. **Storage de snippets** — elige el primer storage tipo `dir/nfs/cifs/cephfs`
   y, si no tiene `snippets` habilitado, lo **añade preservando el content
   existente** (leído de la API — jamás se reconstruye la lista, ver v8.1).
   El cambio se aplica **tras confirmar el despliegue**, no al elegir el storage:
   si cancelas, la config del nodo queda intacta.
5. **VMID y nombre** — propone el siguiente ID libre (`/cluster/nextid`) y
   verifica que el elegido no exista **en todo el cluster** (VMs y CTs de
   cualquier nodo, vía `/cluster/resources`). El nombre se valida como
   hostname RFC (1-63 chars, letras/dígitos/guión).
6. **Autenticación** — tres modos:
   - `1` solo root + contraseña,
   - `2` solo clave SSH (`PermitRootLogin prohibit-password`,
     `PasswordAuthentication no`),
   - `3` clave SSH + contraseña (recomendado).
   La contraseña se hashea **SHA-512 con `mkpasswd` vía stdin** (nunca pasa
   por argv ni queda en texto plano en el YAML). Cada clave SSH pegada se
   valida con `ssh-keygen -lf` — una clave truncada o con typo se rechaza en
   el momento, no cuando la VM ya es inaccesible. Se pueden pegar varias claves
   en una misma línea (p. ej. `clave1 Ana, clave2 Beto`): se separan y se
   valida cada una.
7. **Red** — bridge elegido de una tabla con estado, tipo, IP del nodo y
   comentario de la GUI. La lista sale de la API de Proxmox: Linux bridges, OVS
   y vnets SDN, **también los que están sin enlace** (un bridge interno sin
   puertos con link); los cambios de red sin aplicar no salen. Sin API, respaldo
   con `ip link` (solo `vmbrN`: fuera `docker0`, `fwbr*` y `vmbrXvY`). Una vnet
   SDN no pregunta VLAN. VLAN opcional (1-4094), IPv4/CIDR/gateway, IPv6
   opcional (validada con `python3 ipaddress`), y DNS (cada server validado
   como IP). Con máscara `/32` (gateway fuera de subred, típico en hosting)
   añade `on-link: true` automáticamente.
   Aquí se genera la **MAC fija** con OUI de Proxmox (`BC:24:11:xx:xx:xx`),
   re-generándola si colisiona con alguna VM/CT existente del cluster — es la
   pieza clave de la portabilidad de red (ver la sección del bug v8).
8. **Recursos** — RAM (mín. 512 MB), cores (activa multiqueue virtio-net
   `queues=N` si N>1) y disco (mín. = tamaño virtual de la imagen; verifica
   además el espacio libre real del storage).
9. **Resumen y confirmación** — muestra todo y pide confirmar (`s`/`si`/`sí`).
10. **Generación de YAMLs** — escribe dos snippets con `umask 077` (0600):
    - `user-data-<VMID>.yaml`: hostname/FQDN `.internal`, timezone
      `America/Guayaquil`, growpart, auth según el modo, sysctl IPv6 estático
      (`accept_ra=0`) si aplica, `package_update/upgrade`, paquetes
      (`qemu-guest-agent`, `curl`, `htop`), las claves SSH como escalares YAML
      entre comillas simples (un comentario con `: ` o ` #` ya no las rompe),
      `ssh_deletekeys: false` más una marca `/etc/ssh/.deploy-vm-hostkeys` en
      `bootcmd` que borra las claves de host que traiga la imagen solo la
      primera vez (así cambiar la IP no regenera las claves de host de la VM), DNS
      temporal por `bootcmd` (envuelto en `cloud-init-per instance`: corre
      **solo el primer boot**), y `runcmd` que configura DNS definitivo,
      sshd (`/etc/ssh/sshd_config.d/60-deploy.conf`, aplicado solo si
      `sshd -t` pasa) y — en Ubuntu — un override de netplan por MAC con
      `chmod 600`.
    - `network-data-<VMID>.yaml`: network-config v2 con `match: macaddress`,
      `accept-ra: false`, rutas IPv4/IPv6 y `on-link` cuando corresponde.
    Ambos se validan con PyYAML si está disponible (si falta el módulo se
    salta la validación, no se confunde con "YAML inválido").
11. **Despliegue** — `qm create` (virtio-scsi-single, `discard=on`,
    `iothread=1`, serial0 como consola, `onboot=1`, `--agent`, descripción
    autogenerada con IP/fecha/imagen), import del disco, `qm resize`,
    `qm start`, y espera hasta 600 s a que el **guest-agent responda** (la
    señal de que cloud-init terminó). Todo el detalle queda en
    `/var/log/proxmox-deploy/deploy_VM<ID>_<fecha>.log`.

### Rollback automático

`set -Eeuo pipefail` + `trap` en `INT TERM ERR EXIT`. Cualquier fallo o
Ctrl+C — **incluso dentro de funciones o en los pasos redirigidos al log** —
dispara una única pasada de limpieza: detiene y destruye la VM parcial
(`--purge`), borra los snippets generados y la descarga `.part`, e indica el
log exacto donde quedó el error. Si aún no se había creado nada, lo dice
explícitamente ("No se hicieron cambios en el nodo").

Solo destruye lo que creó **este** script: la VM únicamente si su propio
`qm create` terminó bien, y los snippets únicamente si los escribió él (el VMID
se vuelve a comprobar justo antes de escribirlos). Si otro operador tomó ese ID
mientras respondías las preguntas, el script aborta sin tocar la VM ni los
snippets ajenos.

---

## Selección automática de mirror

Antes de descargar, el instalador **mide qué mirror responde más rápido desde
ese nodo** (sondas de 256 KB en paralelo, techo ~8 s) y usa el ganador tanto
para la imagen como para el archivo de checksums — ambos del *mismo* mirror,
porque si vinieran de mirrors con distinta sincronización el hash no cuadraría
y el script entraría en una re-descarga innecesaria.

**Por qué hace falta:** `cloud.debian.org` y `cdimage.debian.org` son
round-robin DNS sobre el mismo clúster. Cuando alguna de sus IPs está caída,
`wget` se engancha a la IP muerta y se queda **minutos** colgado sin mostrar
progreso (parece que "no descarga"). Los backends individuales del clúster
permiten esquivarla:

```
🌎 Midiendo mirrors para elegir el más rápido...
  gemmei.ftp.acc.umu.se            1577 ms
  laotzu.ftp.acc.umu.se            1576 ms
  saimei.ftp.acc.umu.se            2376 ms
  ✅ Mirror elegido: laotzu.ftp.acc.umu.se
```

(En esa corrida real, los dos frontends no respondieron y quedaron descartados
automáticamente.)

**Sobre "el mirror más cercano":** las imágenes cloud de Debian **no están
espejadas en América**. Se verificó contra la lista oficial de mirrors de
Debian: los espejos regionales (incluido `mirror.cedia.org.ec`, la red
académica de Ecuador, y los de Brasil/Argentina/EE.UU.) sirven `debian-cd`
(las ISOs) pero **no** el árbol `cloud/` — todos devuelven 404. El único
origen es el clúster de `ftp.acc.umu.se` (Suecia), así que lo mejor
alcanzable es elegir su backend más rápido, que es lo que hace el script.

Para **Ubuntu** no hay nada que medir: `cloud-images.ubuntu.com` ya es un CDN
con geo-routing que sirve desde el POP más cercano (por eso baja rápido), así
que con un solo candidato la sonda se salta y no cuesta tiempo.

## Detección genérica (no asume el hardware del nodo)

- **`cpu=`** — `host` en standalone; `x86-64-v2-AES` si hay
  `/etc/pve/corosync.conf` (baseline portable con AES-NI, compatible con
  migración en vivo en clusters heterogéneos).
- **`ssd=1`** — solo si se confirma. Resuelve el storage a sus discos físicos
  (`lvm`/`lvmthin` vía `pvs`, `dir` vía `findmnt` — incluido root-on-ZFS —,
  `zfspool` vía `zpool list`) y consulta `lsblk ROTA`. En storage remoto
  (NFS/CIFS/CephFS/RBD) no se puede saber y el flag se omite — nunca se asume.
- **Storage y bridge** — se listan los realmente disponibles del nodo; los bridges, con su estado (activo, sin enlace, apagado).
- **`queues=`** — multiqueue virtio-net cuando `cores > 1`.
- **Disco mínimo** — leído de la imagen real con `qemu-img info`, no
  hardcodeado (Debian 13 = 3 GB, Ubuntu noble = 3.5 GB, etc.).

---

## El bug de red que motivó la v8 (portabilidad)

El `network-config v2` emparejaba la interfaz del guest **por driver**:

```yaml
ethernets:
  eth0:
    match:
      driver: virtio*
```

…y el override de netplan de Ubuntu la fijaba por **nombre hardcodeado**
(`ens18`). Ninguna de las dos formas es portable:

- **`match: driver:`** es un concepto de netplan. Debian genericcloud **no trae
  netplan**: cloud-init renderiza a `systemd-networkd`/ENI (`ifupdown`) y ahí el
  match por driver **no se traduce**, así que la interfaz nunca recibe la
  configuración → la VM arranca **sin ruta ni internet** (cloud-init se queda
  colgado en `package_upgrade` porque no hay red, y el guest-agent nunca llega
  a instalarse).
- **`ens18` hardcodeado** solo acierta en los nodos donde el guest nombra así la
  NIC; con otra máquina/BIOS/imagen puede ser `enp6s18`, `eth0`, etc.

### El fix: emparejar por MAC

El instalador **genera una MAC fija** con el OUI de Proxmox (`BC:24:11`),
la fija en `net0` y empareja la interfaz por esa MAC — igual que hace el propio
Proxmox en su config nativa:

```yaml
ethernets:
  nic0:
    match:
      macaddress: "bc:24:11:xx:xx:xx"
```

El match por MAC se traduce correctamente a **cualquier renderer** (ENI de
Debian, systemd-networkd, netplan de Ubuntu) y no depende del nombre de la NIC
ni de renombrarla. Además la MAC se regenera si ya existe en alguna VM/CT del
cluster (los nodos con IPs/MACs gestionadas a mano a veces tienen duplicados).

Caso real: VM 109 `dns` (Debian 13) desplegada con la versión anterior quedó
sin internet por exactamente este motivo.

---

## Auditoría v8.1 — qué se corrigió y por qué

Auditoría completa del script, con cada hallazgo verificado empíricamente y
cubierto por la suite de pruebas (`tests/`). En orden de gravedad:

### Críticos

1. **El rollback no cubría fallos dentro de funciones.** `set -e` sin `-E` no
   hereda el trap `ERR` en funciones — y el 100% del script corre en
   funciones. Un fallo de `qm create`/`qm resize` (cuya salida además va
   redirigida al log) mataba el script **en silencio**: sin mensaje, sin
   limpieza, dejando VM parcial y snippets huérfanos. Fix: `set -Eeuo
   pipefail` + trap también en `EXIT` (los `exit 1` explícitos tampoco
   disparan `ERR`), con guard anti-doble-ejecución.
2. **El checksum de Ubuntu nunca se verificaba.** El archivo de sumas
   upstream lista la imagen con su nombre original
   (`noble-server-cloudimg-amd64.img`), pero el script la renombra en caché
   (`ubuntu-24.04-...`) y buscaba ese nombre → nunca había match → "saltando
   verificación" **siempre**, en los tres Ubuntus. Fix: buscar por el
   `basename` de la URL. (En Debian sí funcionaba porque el nombre coincide.)
3. **Un typo en el modo de autenticación creaba una VM inaccesible.** La
   opción no se validaba: con "4" o "33" no entraba ni en la rama de password
   ni en la de claves → VM sin password Y sin claves, sin acceso ni por
   consola serial. Fix: validar 1/2/3 en loop.
4. **Disco mínimo hardcodeado en 2 GB.** Las imágenes miden más (Debian 13 =
   3 GB, noble = 3.5 GB) y `qm resize` no puede encoger → el deploy fallaba
   (y por el punto 1, fallaba en silencio). Fix: mínimo = tamaño virtual real
   leído con `qemu-img info`.

### Medios

5. **`pvesm set --content` podía destrozar la config del storage.** Leía la
   columna *tipo* de `pvesm status` creyendo que era el content y reconstruía
   la lista desde una whitelist → podía dejar el storage solo con
   `snippets,images`, borrando `iso`, `vztmpl`, `backup`, `import` (PVE 8.2+)
   de la config del nodo. Fix: leer el content real de la API
   (`/storage/<id>`) y **solo añadir** `snippets` si falta; si no se puede
   leer, no tocar nada. *Si la versión vieja corrió en tu nodo, revisa
   `/etc/pve/storage.cfg` — los archivos no se pierden, pero los tipos de
   content pueden haber desaparecido del GUI.*
6. **VMID verificado solo en el nodo local.** En cluster, un ID usado en otro
   nodo pasaba el chequeo y `qm create` fallaba después. Fix:
   `/cluster/resources` (VMs y CTs de todos los nodos), con fallback local.
7. **Descarga parcial quedaba como caché "válida".** Un Ctrl+C al 60% dejaba
   el archivo troceado; con el punto 2, en Ubuntu se habría importado
   corrupto. Fix: descargar a `.part` y renombrar solo al completar.
8. **Claves SSH sin validar** (typo en modo 2 = VM inaccesible) → `ssh-keygen
   -lf` por clave. **DNS sin validar** (texto arbitrario acababa en dos YAMLs
   y en `--nameserver`) → cada server debe ser IPv4/IPv6 válida. **VLAN
   inválida abortaba** el script entero → ahora re-pregunta, como el resto.
9. **`bootcmd` corría en CADA arranque** y pisaba el `/etc/resolv.conf`
   definitivo (en Ubuntu destruía el symlink a systemd-resolved en cada
   reboot). Fix: `cloud-init-per instance` — solo el primer boot.
10. **MAC aleatoria sin chequeo de colisión** → se regenera si ya existe en
    `/etc/pve/nodes/*/{qemu-server,lxc}/`.

### Menores

- Índice de storage validado en loop (input basura rompía la aritmética).
- `chmod 600` del override de netplan (netplan ≥22.04 avisa de permisos).
- Solo bridges `vmbrN` en el selector (fuera `docker0` y similares).
- Timeout del guest-agent 300→600 s (con `package_upgrade` y mirror lento,
  300 s daba falsos "revisa cloud-init manualmente").
- La confirmación acepta `s`, `si` y `sí` (antes "si" cancelaba el deploy).
- `clear` tolerante sin TTY (vía ssh no interactivo `set -e` mataba el script
  en la primera línea).
- PyYAML ausente ya no se reporta como "YAML inválido".

---

## v8.2 — la caché de imágenes ya no caduca sola

**El síntoma:** cada dos por tres había que esperar 350 MB de descarga aunque la
imagen ya estuviera en el nodo.

**La causa:** `trixie/latest/` (Debian) y `noble/current/` (Ubuntu) son punteros
**móviles**. El upstream republica la imagen cada 1-2 semanas y el checksum
cambia con ella — Debian sacó builds de trixie el 1, 15 y 23 de junio, el 6, 12
y 22 de julio, y el 3 y 10 de agosto de 2026; bookworm llegó a publicar dos días
seguidos. Como el script guardaba la imagen bajo un nombre fijo y la validaba
contra el checksum de `latest/`, la caché **se invalidaba sola en cada rebuild**
y se re-descargaba entera aunque el archivo local estuviera perfecto.

**El arreglo:** la caché se indexa por build. El nombre en disco lleva los 12
primeros caracteres del hash:

```
/var/lib/vz/template/iso/debian-13-genericcloud-amd64-0ce1f1d67573.qcow2
```

De ahí salen tres propiedades:

- Una build ya descargada **no se vuelve a bajar jamás**: si el hash que publica
  el upstream ya está en disco, se verifica (lo que de paso detecta corrupción
  en el disco) y se usa.
- Cuando el upstream **sí** publicó algo nuevo, se avisa y **se ofrece** en vez
  de imponerlo: `¿Usar la imagen en caché y no descargar? (s/n)` (Enter = sí), mostrando la
  antigüedad de la que tienes y cuántos MB pesa la nueva. El default es usar la
  caché, porque cloud-init hace `package_upgrade` en el primer arranque y la VM
  queda parcheada igual. Para automatizar: `IMAGE_REFRESH=never` (siempre caché)
  o `IMAGE_REFRESH=always` (siempre la última).
- Varias builds **conviven**, así que se puede volver a una anterior. Al terminar
  se informa cuántas hay y cuánto ocupan, y se ofrece borrarlas — nunca se borra
  nada sin preguntar.

Extras que caen de lo mismo: si el mirror falla teniendo una build previa en
caché, se despliega con ella en vez de abortar; y si no se puede bajar el archivo
de sumas, se reutiliza lo cacheado en lugar de descargar algo no verificable.

**Migración automática:** los nodos que venían de v8.1 tienen el archivo con el
nombre viejo. En la primera corrida se le calcula el hash y se reetiqueta, así
que si resulta ser la build vigente **no se descarga nada**.

---

## Publicar una versión (autoactualización)

Al arrancar, el script se compara con la copia publicada en GitHub y **solo se
reemplaza si la publicada tiene una versión mayor** (`VERSION="x.y"`, comparada
con `sort -V`). Si es igual no hace nada, y si es menor —una copia de prueba más
nueva que la publicada— **no baja de versión**. Si no puede leer la versión de la
descarga, no instala nada.

Los nodos leen la rama **`estable`**, no `master`: así un push a `master` ya no es
un despliegue como root en todos los nodos. `master` queda para desarrollo.

Para publicar una versión:

1. Subir `VERSION` en `deploy-vm.sh` (y la línea 3 de la cabecera).
2. Probar en un nodo sin que se pise con la publicada: `deploy-vm.sh --sin-actualizar`
   (y ahora además nunca baja de versión, así que una copia más nueva se respeta).
3. Publicar = llevar el commit a `estable`: `git push origin <commit>:estable`.

**Nodos que todavía no han visto la v8.8.** Los que corren v8.5–v8.7 siguen
leyendo `master`, así que mientras quede alguno hay que empujar cada versión a
`estable` **y también a `master`**. Un nodo ya actualizado a v8.8 o superior lee
solo `estable`.

---

## Suite de pruebas

Dos bancos de pruebas complementarios.

### `tests/test-image-cache.sh` — caché de imágenes (41 aserciones)

Corre en **segundos, sin red y sin Proxmox**: monta un upstream falso en un
directorio temporal y stubea `wget`, de modo que se pueden forzar a voluntad
casos que en la vida real tardan semanas en aparecer.

```bash
bash tests/test-image-cache.sh ./deploy-vm.sh
```

Cubre: primera descarga y nombre por build · segunda corrida sin descargar ·
republicación del upstream con default = usar caché · elegir bajar la nueva
conservando la vieja · `IMAGE_REFRESH=never|always` · migración del esquema
v8.1 · caché corrupta · mirror caído con fallback a la build anterior ·
upstream sin archivo de sumas · `prune_old_builds` sin TTY (informa, no borra).

### `tests/test-validadores.sh` — validadores y decisión de snippet (22 asserts)

```bash
bash tests/test-validadores.sh deploy-vm.sh
```

Cubre `valid_ipv4`, `valid_cidr`, `valid_ipv6_addr`, `valid_ipv6_cidr` y la tabla
de `net_snippet_needed`, más que `valid_ipv4` no pise las globales `a b c d`.

> **Trampa al escribir este test:** extraer funciones del script con rangos `sed`
> encadenados (`/^f()/,/^}/`) **mezcla definiciones**, porque `valid_ipv4` y
> `valid_cidr` son de una línea y no cierran con `}` en columna 0. Durante la
> auditoría eso hizo que `zzz::1/64` pareciera válida: era el arnés, no el
> validador. El test extrae cada función con un parser que respeta ese detalle.

### `tests/test-vm-description.sh` — notas de la VM (3 combinaciones)

Genera de verdad `IP_CHANGE_NOTE` y `VM_DESCRIPTION` para `/24`, `/32` e IPv6.
Existe porque `bash -n` **no** detecta esta familia de fallos y dos de ellos
llegaron a producción:

- **Backticks sin escapar** dentro de `VM_DESCRIPTION`, que es una cadena entre
  comillas dobles: el Markdown se convertía en sustitución de comandos y salía
  `cicustom: command not found`, con `set -e` abortando el despliegue.
- **`$(...)` dentro de una asignación**: bajo `set -e` el estado de una
  asignación es el de su última sustitución, así que un `[ ... ]` que da falso
  mataba el script. Por eso el motivo se calcula antes, con `if`.

```bash
bash tests/test-vm-description.sh deploy-vm.sh
```

### `tests/test-claves.sh` — claves SSH y entrada del teclado

Comprueba que varias claves pegadas en una línea se separan y entran todas
(una rota en medio se ignora sin perder las buenas), y que lo tecleado antes de
una pregunta se descarta: un Enter de más ya no responde solo la pregunta
siguiente.

```bash
bash tests/test-claves.sh deploy-vm.sh
```

### `tests/test-bridges.sh` — detección de bridges

Simula la API (`pvesh`), `/sys/class/net` e `ip`: comprueba que un bridge sin
enlace aparece, que los cambios sin aplicar no salen, el orden natural
(`vmbr1` antes que `vmbr10`), que Enter elige `vmbr0`, que una VLAN cuya
subinterfaz `<puerto>.<vlan>` pasaría de 15 caracteres en un bridge no
VLAN-aware se rechaza antes de crear nada, que una vnet SDN no
pregunta VLAN y el respaldo sin API.

```bash
bash tests/test-bridges.sh deploy-vm.sh
```

### `tests/run-tests.sh` — deploy completo E2E (59 aserciones)

```bash
bash tests/run-tests.sh /root/deploy-vm.sh
```

Stubea `qm`/`pvesh`/`pvesm`/`ip`/`qemu-img`, así que **no crea ninguna VM real**;
`wget`, `mkpasswd`, `ssh-keygen` y `python3` sí son reales (descargas y checksums
genuinos). Cuatro corridas: Debian con IPv6 y VLAN, Ubuntu con `/32` on-link,
rollback con `qm resize` fallando, y abort temprano.

Tres defectos del propio banco, corregidos en la v8.6 (los tres daban resultados
engañosos, no del instalador):

- **No copiaba el script bajo prueba.** Lo esperaba ya en `$D`; si faltaba, las 4
  corridas salían con `exit 127` y ~48 aserciones fallaban en bloque, como si el
  instalador estuviera roto. Ahora recibe la ruta como argumento y lo copia.
- **Probaba la versión de GitHub, no la local.** Desde la v8.5 el script se
  autoactualiza al arrancar, así que se sustituía a sí mismo antes de ejecutarse.
  El banco exporta `DEPLOY_VM_UPDATED=1` para desactivarlo.
- **Dos aserciones dependían del estado de la caché.** Solo aceptaban el mensaje
  de la rama de descarga, así que pasaban con caché limpia y fallaban con caché
  caliente. Ahora aceptan ambas ramas, con un patrón que además no depende del
  locale (`.` no casa con la `é` en un `grep` orientado a bytes).

Corre en cualquier Debian SIN Proxmox (se usó un VPS limpio) y hace descargas y
checksums **reales**. Los comandos PVE se **stubean** —
`qm`/`pvesh`/`pvesm`/`ip` falsos que no crean nada real pero registran sus
argumentos para asertar sobre ellos — mientras que descargas, checksums,
`mkpasswd`, `ssh-keygen`, `findmnt`/`lsblk` y PyYAML son **reales**. Incluso
`qemu-img` se sustituye por un parser del header qcow2 real (el virtual-size
está en el offset 24, big-endian), así el test del disco mínimo mide la
imagen de verdad.

| Run | Escenario | Qué prueba |
|-----|-----------|------------|
| A | Debian 13 · auth 3 · IPv6 · VLAN 800 | Checksum sha512, hash SHA-512 real, match por MAC, ruta `::/0`, `cloud-init-per`, rechazo de: VMID ocupado en cluster, auth inválida, clave SSH basura, VLAN 5000, DNS no-IP; filtro de bridges; `pvesm set` preservando content; `tag=`/`queues=`/`cpu host`; permisos 600 |
| B | Ubuntu 24.04 · solo clave · /32 | **Checksum sha256 por fin verificado**, disco mínimo 4 GB medido de la imagen, `on-link: true`, override netplan por MAC + chmod 600, `prohibit-password`, sin hash de password, sin multiqueue con 1 core |
| C | `qm resize` falla a mitad del deploy | **El rollback se ejecuta** (fix `set -E`), destruye la VM parcial y borra los snippets — antes moría en silencio. Además: la caché heredada de v8.1 se reetiqueta sin re-descargar y la 2ª corrida no baja nada |
| D | Opción de SO inválida | Abort temprano limpio: "No se hicieron cambios en el nodo" |

Para correrla:

```bash
scp deploy-vm.sh tests/run-tests.sh root@<host-debian>:/root/deploy-test/
ssh root@<host-debian> "apt-get install -y python3-yaml && bash /root/deploy-test/run-tests.sh"
```

Resultado esperado: `FAIL: 0 — 🟢 TODAS LAS PRUEBAS PASARON`.
Descarga ~1 GB de imágenes reales la primera vez (quedan cacheadas en
`/var/lib/vz/template/iso/`).

---

## v8.9 — el locale que hacía fallar a cloud-init

Primer despliegue real con la v8.8: la VM salió perfecta —IP correcta, agente
activo, disco redimensionado— y el script terminó con `[AVISO] cloud-init
terminó con errores (error)`. El único módulo caído era `locale`:

```
'locale' ... ['update-locale', '--locale-file=/etc/default/locale',
              'LANG=en_US.UTF-8'] Exit code: 255
```

Las imágenes **genericcloud de Debian** traen el paquete `locales` instalado pero
`/etc/locale.gen` vacío: los únicos locales generados son `C`, `C.utf8` y `POSIX`.
Pedir `en_US.UTF-8` en el user-data es pedir uno que no existe, así que
`update-locale` sale con 255 y cloud-init marca la ejecución como fallida.
El sistema se queda en `LANG=C.UTF-8`.

El user-data pide ahora **`locale: C.UTF-8`**, que está siempre generado tanto en
Debian como en Ubuntu, así que el módulo ya no puede fallar. Para un servidor es
equivalente o mejor que un locale regional: es UTF-8 y no arrastra las sorpresas
de ordenación ni de formato numérico de `en_US`. Las VMs de Ubuntu, donde
`en_US.UTF-8` sí estaba generado, también quedan en `C.UTF-8`.

**El defecto venía del primer commit del repo**, no de la v8.8: la línea
`locale: en_US.UTF-8` está desde `3a44083` y llevaba años fallando en silencio.
Lo que cambió es que la v8.7 añadió la comprobación de `cloud-init status`, y es
ella la que lo destapó. O sea: la comprobación hizo su trabajo.

---

## v8.7 — reinicio tras el upgrade del primer arranque

El primer arranque hace `apt upgrade` (`package_upgrade: true`) y **nunca
reiniciaba**. Si el upgrade tocaba el kernel, la VM seguía corriendo el viejo y
cualquier módulo que no estuviera ya cargado fallaba. Por ejemplo `nf_tables`:

```
# ufw status
ERROR: problem running iptables: iptables v1.8.11 (nf_tables):
Could not fetch rule set generation id: Invalid argument
```

Tres formas de llegar ahí, todas detectadas:

| Caso | Cómo se detecta |
|---|---|
| Kernel nuevo con otra ABI | hay un `vmlinuz` más nuevo en `/boot` que `uname -r` |
| Kernel actualizado **en el mismo sitio** (mismo `uname -r`, nueva revisión) | `uname -v` no contiene la versión del paquete `linux-image-$(uname -r)` |
| Módulos borrados (incidente `resolvconf`, ver `b691dc3`) | no existe `/lib/modules/$(uname -r)/kernel` |
| Ubuntu | además `/var/run/reboot-required` |

El chequeo va como **último paso de `runcmd`** y deja una marca en `/run` (tmpfs,
desaparece con el reinicio). `power_state` reinicia al final de cloud-init solo si
existe la marca: las VMs sin cambio de kernel no reinician. No se usa
`write_files` porque esa clave ya existe en la rama IPv6 y se duplicaría.

**La espera también cambia.** El guest agent se instala en la fase de paquetes,
*después* del upgrade, así que su primer ping no significa que cloud-init haya
terminado. Ahora se espera en tres fases: agente → `cloud-init status: done` →
si hubo reinicio, la VM de vuelta con otro `boot_id`. Límite 900 s.

Y `SUCCESS=true` se marca **antes** de esa espera: hasta ahora un Ctrl+C durante
los minutos del primer arranque disparaba el trap `INT` y hacía
`qm destroy --purge` de una VM que estaba bien.

## v8.6 — correcciones de la auditoría

`AUDITORIA-v8.5.md` recoge 12 hallazgos. Los tres de severidad alta estaban en
`--cambiar-ip`, y los tres se han corregido:

- **A1** — no validaba la IPv6 tecleada, aunque el script tiene los validadores y
  el flujo de despliegue sí los usa. Un typo hacía que netplan rechazara el
  fichero entero: VM sin red, y como el modo apaga y enciende, sin acceso.
- **A2** — en una VM sin `cicustom` (creada a mano), escribía el snippet y **no lo
  referenciaba nunca**: mensajes de éxito, reinicio, y la IP sin cambiar. Fallo
  silencioso, la peor categoría aquí. Ahora el `cicustom` se arma pieza a pieza.
- **A3** — si la VM no se apagaba en 60 s se seguía igual a `qm start`, que falla
  con «already running» y dispara el rollback: el usuario leía «fallo al cambiar
  la IP» sin saber la causa real. Ahora fuerza el apagado o aborta diciéndolo.

Y de las medias/bajas: el DNS se lee del snippet antes de caer a los públicos
(pisar el resolver de un ISP con 8.8.8.8 no es aceptable), la `ip6` va siempre a
`ipconfig0`, la confirmación acepta «si»/«yes» como el resto del script, las 22
lecturas pasan a `read -r`, y `valid_ipv4` ya no contamina las globales `a b c d`.

## v8.4 — el snippet de red solo donde hace falta

La consecuencia de lo anterior era fea: **todas** las VMs pagaban el precio de
perder la pestaña Cloud-Init, para cubrir dos casos raros. Desde la v8.4 el
`network=` del `cicustom` **solo se añade cuando el generador nativo de Proxmox
se queda corto**:

| Caso | Snippet | Pestaña Cloud-Init del panel |
|---|---|---|
| IPv4 `/32` (gateway fuera de la subred) | sí, hace falta `on-link` | no aplica la IP → usar `--cambiar-ip` |
| IPv6 estático | sí, hace falta `accept-ra: false` | no aplica la IP → usar `--cambiar-ip` |
| **Todo lo demás (`/24`, `/30`… sin IPv6)** | **no** | **funciona** |

Para una VM normal la config nativa es equivalente — **también empareja por
MAC**, que era todo el motivo del arreglo de la v8:

```
- type: physical
  name: eth0
  mac_address: 'bc:24:11:fa:5e:17'
  subnets:
  - type: static
    address: '192.0.2.3'
    netmask: '255.255.255.0'
    gateway: '192.0.2.1'
```

`--cambiar-ip` funciona en los dos modos y **migra de uno al otro**: si la nueva
configuración deja de necesitar snippet lo retira del `cicustom` y la pestaña del
panel vuelve a funcionar; si pasa a necesitarlo, lo crea y avisa de que el panel
deja de servir. Las notas de cada VM dicen cuál de los dos casos es el suyo.

**`--cambiar-ip` re-aprovisiona la VM entera.** Cambiar la IP cambia el
`instance-id`, y cloud-init vuelve a ejecutar todo el user-data como si la VM
fuera nueva: la contraseña de root vuelve a la del despliegue (el `chpasswd` del
user-data), se repite el `apt upgrade` (y la VM puede reiniciarse sola si cambia
el kernel) y, en las VMs creadas antes de la v8.8 —cuyo user-data no lleva
`ssh_deletekeys: false`—, cambian las claves de host SSH, así que hay que borrar
la entrada vieja de `known_hosts`. El script avisa de todo esto antes de pedir
confirmación.

En las VMs Ubuntu hay un efecto más: el user-data escribe
`/etc/netplan/99-cloud-init-override.yaml` con la IP, el gateway y el DNS **del
despliegue**, y al re-ejecutarse lo reescribiría con la IP vieja (sola o junto a
la nueva). Por eso `--cambiar-ip` quita ese elemento del `runcmd` del user-data
(tras el respaldo y comprobando que el YAML sigue cargando; si algo falla,
restaura) y borra el fichero viejo dentro de la VM antes de apagarla. Con la VM
apagada eso último no se puede hacer desde fuera: el script avisa de que hay que
borrarlo desde la consola. Al terminar avisa también si el agente invitado sigue
viendo la IP vieja.

## v8.3 — cambiar la IP de una VM ya creada

La pestaña **Cloud-Init → IP Config** del panel de Proxmox **no funciona** en las
VMs que crea este instalador, y no da ningún error: se cambia la IP, se pulsa
*Regenerate Image*, se apaga y enciende… y la máquina sigue igual.

Son **dos mecanismos encadenados**, hay que resolver los dos:

1. **`cicustom` con `network=` anula `ipconfig0`.** El script crea la VM con
   `--cicustom user=…,network=…snippets/network-data-<VMID>.yaml`, necesario
   porque el generador propio de Proxmox produce cloud-init *network-config v1*,
   que no admite `on-link` (imprescindible con un `/32` cuyo gateway está fuera
   de la subred) y pierde la IPv6. Cuando ese `network=` existe, Proxmox entrega
   el snippet y **descarta `ipconfig0`** — que es justo lo único que escribe la
   pestaña del panel.

   Trampa añadida: **`qm cloudinit dump <id> network` miente en este caso.**
   Muestra lo que Proxmox generaría por su cuenta (o sea, `ipconfig0`), no el
   snippet que de verdad se entrega. La única fuente fiable es el invitado:
   `qm guest cmd <id> network-get-interfaces`.

2. **Editar el snippet no cambia el `instance-id`.** Proxmox lo calcula a partir
   de su propia configuración, no del contenido del snippet. Y cloud-init solo
   reaplica la red cuando ese id cambia: si es el mismo se considera ya
   aprovisionado y deja `/etc/netplan/50-cloud-init.yaml` intacto.

Por eso existe el modo nuevo, que hace la secuencia completa:

```bash
/root/deploy-vm.sh --cambiar-ip <VMID>
```

Lee la MAC y el snippet reales de la VM, pide la IP/gateway nuevos (IPv6
opcional), y entonces: respalda a `/root/backups/`, regenera el snippet, pone
`ipconfig0` en sincronía (no lo lee cloud-init, pero evita que el panel muestre
datos falsos), `qm cloudinit update`, `cloud-init clean --logs` dentro del
invitado, **apaga y enciende** la VM —un `reboot` no vale, el disco cloud-init se
adjunta al arrancar— y verifica la IP contra el agente invitado.

Si la VM **no** usa snippet de red, lo detecta y te dice que ahí sí sirve el
panel, sin tocar nada.

> **Seguridad:** el `trap` de rollback del despliegue hace `qm destroy --purge`.
> Este modo trabaja sobre VMs con datos, así que **lo desarma antes de nada** y
> arma otro —solo después del respaldo— que restaura los snippets y nunca
> destruye la VM.

## Uso

```bash
/root/deploy-vm.sh                      # desplegar una VM nueva (interactivo)
/root/deploy-vm.sh --cambiar-ip <VMID>  # cambiar IP/gateway de una existente
/root/deploy-vm.sh --help
```

Es interactivo. Al terminar imprime cómo entrar (`qm terminal <vmid>` /
`ssh root@<ip>`) y dónde quedó el log del despliegue
(`/var/log/proxmox-deploy/`).

## Notas

- Las imágenes cloud quedan cacheadas en el nodo entre despliegues, indexadas
  por build y re-verificadas por checksum en cada uso. Una build ya descargada
  no se vuelve a bajar (ver "v8.2" arriba).
- El SO se instala con `qemu-guest-agent`; el instalador espera a que responda
  como confirmación de que cloud-init terminó.
- Los snippets generados (`user-data-*.yaml` con el hash del password) quedan
  con permisos 0600 en el storage de snippets del nodo.
- Para cambiar la IP de una VM ya creada usa `--cambiar-ip <VMID>`, **nunca** la
  pestaña Cloud-Init del panel (ver "v8.3" arriba). Las notas de cada VM llevan
  ese recordatorio.
- `.gitattributes` fuerza `eol=lf`: un CRLF hace que Linux responda
  `No such file or directory` al ejecutar el script.
