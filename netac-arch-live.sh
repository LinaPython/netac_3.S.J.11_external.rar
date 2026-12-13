#!/usr/bin/env bash
# netac-arch-live.sh
# Automatiza, no TTY do Arch Linux Live, tudo que o repositorio
# https://github.com/AurelioGuilherme/recuperacao-ssd-ig5236 precisa ANTES da gravacao:
#   dependencias -> clonar repo -> clonar upstream -> baixar+verificar o .rar ->
#   extrair os .fw -> diagnostico -> vfio -> check (somente leitura)
#
# A etapa que GRAVA no SSD (06-run.sh) NAO roda sozinha: voce chama de proposito com
#   ./netac-arch-live.sh run
# e o proprio 06-run.sh ainda pede que voce digite "ESTOU PRONTO".
#
# Uso:
#   ./netac-arch-live.sh            prepara tudo e roda o check (nao grava nada)
#   ./netac-arch-live.sh run        roda o 06-run.sh (GRAVA; apaga o SSD)
#   ./netac-arch-live.sh pos        depois do corte de energia: instala deps + 07-verificar
#   ./netac-arch-live.sh desfazer   devolve o SSD ao driver nvme (desfazer-vfio.sh)
#
# Variaveis opcionais:
#   WORKDIR=/tmp/netac   onde trabalhar (padrao /root/netac)
#   NETAC_DEV=0000:01:00.0   endereco PCI, se houver mais de um InnoGrit
#   USAR_ULTIMO=1        usa o ultimo commit dos repositorios em vez dos fixados abaixo
#   FORCAR=1             ignora a checagem de IOMMU

set -uo pipefail

# ---------------------------------------------------------------- configuracao
REPO_URL="https://github.com/AurelioGuilherme/recuperacao-ssd-ig5236"
REPO_COMMIT="7c7f60d71f03c9cb4feb5169b9d3fdb7d8c9df13"
UP_URL="https://github.com/Egorich-print/netac-nv7000-recovery"
UP_COMMIT="7b2f464871f6c2443691114046c7689e5bba4e4d"

RAR_URL="https://github.com/LinaPython/netac_3.S.J.11_external.rar/releases/download/2/netac_3.S.J.11_external.rar"
RAR_NAME="netac_3.S.J.11_external.rar"
RAR_SIZE=51530689
RAR_SHA="fc0f74f46aba91874b574f9c42d8abb7bf9c19d039e68a74a015df85d1d71b3c"

WORKDIR="${WORKDIR:-/root/netac}"
REPO_DIR="$WORKDIR/recuperacao-ssd-ig5236"
RAR_PATH="$WORKDIR/$RAR_NAME"
SCRIPTS="$REPO_DIR/scripts/linux"
PKGS=(git python pciutils nvme-cli smartmontools f3 parted e2fsprogs unrar sudo util-linux)

# ---------------------------------------------------------------- utilitarios
info()  { printf '\033[1;34m[info]\033[0m %s\n' "$*"; }
ok()    { printf '\033[1;32m[ ok ]\033[0m %s\n' "$*"; }
aviso() { printf '\033[1;33m[aviso]\033[0m %s\n' "$*"; }
erro()  { printf '\033[1;31m[erro]\033[0m %s\n' "$*" >&2; }
die()   { erro "$*"; exit 1; }
etapa() { printf '\n\033[1;36m=== %s ===\033[0m\n' "$*"; }

[ "$(id -u)" -eq 0 ] || die "Rode como root (no Arch Live voce ja e root no TTY)."
command -v pacman >/dev/null || die "Este script e para Arch Linux (usa pacman)."

# ---------------------------------------------------------------- etapas
checa_rede() {
    etapa "Rede"
    if ! curl -fsI --max-time 15 https://github.com >/dev/null 2>&1; then
        erro "Sem acesso a https://github.com."
        cat >&2 <<'EOF'
  Cabo:  dhcpcd   (ou: systemctl start dhcpcd)
  Wi-Fi: iwctl
           device list
           station wlan0 scan
           station wlan0 get-networks
           station wlan0 connect "NOME_DA_REDE"
         (troque wlan0 pelo nome mostrado em 'device list')
  Teste: ping -c2 github.com
EOF
        exit 1
    fi
    ok "GitHub acessivel."
    # relogio errado quebra TLS/assinaturas de pacotes
    timedatectl set-ntp true >/dev/null 2>&1 || true
}

instala_deps() {
    etapa "Dependencias (pacman)"
    mkdir -p /tmp/pkgcache
    local P=(pacman -Sy --needed --noconfirm --cachedir /tmp/pkgcache "${PKGS[@]}")
    if ! "${P[@]}"; then
        aviso "pacman falhou. Tentando reinicializar o chaveiro de assinaturas e repetir..."
        pacman-key --init && pacman-key --populate archlinux
        "${P[@]}" || die "Nao consegui instalar: ${PKGS[*]}. Se faltar espaco, use WORKDIR=/tmp/netac."
    fi
    command -v unrar >/dev/null || die "unrar nao foi instalado."
    ok "Dependencias prontas."
}

preflight_kernel() {
    etapa "Kernel / IOMMU / VFIO"
    info "Kernel: $(uname -r)"
    modprobe iommufd 2>/dev/null || true
    modprobe vfio-pci 2>/dev/null || die "Nao consegui carregar vfio-pci neste kernel."
    [ -e /dev/iommu ] || aviso "/dev/iommu ausente: o kernel pode nao ter iommufd. O passo 04 pode falhar."
    if [ -r /proc/config.gz ]; then
        zcat /proc/config.gz | grep -q '^CONFIG_VFIO_DEVICE_CDEV=y' \
            || aviso "CONFIG_VFIO_DEVICE_CDEV nao esta '=y' neste kernel (o 04 precisa de /dev/vfio/devices/vfioN)."
    fi
    if [ -z "$(ls /sys/class/iommu 2>/dev/null)" ]; then
        erro "IOMMU parece DESLIGADO (/sys/class/iommu vazio)."
        erro "Ligue na BIOS: AMD -> IOMMU/AMD-Vi (e SVM); Intel -> VT-d. Depois reinicie o Live."
        [ "${FORCAR:-0}" = "1" ] || die "Abortando (use FORCAR=1 para ignorar)."
    else
        ok "IOMMU ativo."
    fi
    info "Dispositivos InnoGrit (vendor 1dbe):"
    lspci -nn -d 1dbe: || true
    lspci -d 1dbe: | grep -q . || die "Nenhum dispositivo InnoGrit encontrado. Confira o SSD no slot M.2."
}

clona_pinado() {  # clona_pinado URL DESTINO COMMIT
    local url="$1" dest="$2" commit="$3"
    if [ -d "$dest/.git" ]; then
        info "$dest ja existe; mantendo."
    else
        git clone -q "$url" "$dest" || die "Falha no git clone de $url"
    fi
    if [ "${USAR_ULTIMO:-0}" != "1" ]; then
        git -C "$dest" checkout -q --detach "$commit" \
            || die "Nao achei o commit $commit em $url (use USAR_ULTIMO=1 para pegar o mais novo)."
    fi
    ok "$(basename "$dest") @ $(git -C "$dest" rev-parse --short HEAD)"
}

prepara_repos() {
    etapa "Repositorios"
    mkdir -p "$WORKDIR"
    clona_pinado "$REPO_URL" "$REPO_DIR" "$REPO_COMMIT"
    mkdir -p "$REPO_DIR/vendor"
    clona_pinado "$UP_URL" "$REPO_DIR/vendor/netac-nv7000-recovery" "$UP_COMMIT"
    bash "$SCRIPTS/01-baixar-upstream.sh" || die "01-baixar-upstream.sh falhou."
}

confere_rar() {
    [ -f "$RAR_PATH" ] || return 1
    [ "$(stat -c %s "$RAR_PATH")" -eq "$RAR_SIZE" ] || return 1
    [ "$(sha256sum "$RAR_PATH" | awk '{print $1}')" = "$RAR_SHA" ]
}

baixa_rar() {
    etapa "Download do pacote de firmware"
    local i
    for i in 1 2 3; do
        if confere_rar; then
            ok "RAR OK: $RAR_SIZE bytes, SHA-256 confere."
            return 0
        fi
        if [ -f "$RAR_PATH" ]; then
            aviso "Arquivo existente nao confere (tamanho $(stat -c %s "$RAR_PATH")); apagando e baixando de novo."
            rm -f "$RAR_PATH"
        fi
        info "Tentativa $i/3: $RAR_URL"
        curl -fL --retry 5 --retry-delay 3 -C - -o "$RAR_PATH" "$RAR_URL" || rm -f "$RAR_PATH"
    done
    confere_rar && { ok "RAR OK."; return 0; }
    die "O RAR nao confere (esperado $RAR_SIZE bytes, SHA-256 $RAR_SHA). NAO prossiga com outro arquivo."
}

extrai_fw() {
    etapa "Extracao dos 3 .fw (unrar) + verificacao SHA-256"
    bash "$SCRIPTS/02-extrair-firmware-3SJ11.sh" "$RAR_PATH" || die "02-extrair falhou."
}

roda_script() {  # roda_script NOME
    local s="$SCRIPTS/$1"
    [ -f "$s" ] || die "$s nao encontrado. Rode ./netac-arch-live.sh primeiro."
    ( cd "$REPO_DIR" && bash "$s" )
}

# ---------------------------------------------------------------- modos
modo_preparar() {
    checa_rede
    instala_deps
    preflight_kernel
    prepara_repos
    baixa_rar
    extrai_fw
    etapa "03 - Diagnostico (somente leitura)"
    roda_script 03-diagnostico.sh || aviso "03 terminou com avisos."
    etapa "04 - Isolar o SSD no vfio-pci"
    roda_script 04-preparar-vfio.sh || die "04 falhou. Veja a mensagem acima."
    etapa "05 - Check (somente leitura: hashes + identidade)"
    roda_script 05-check.sh || die "05 falhou."
    cat <<EOF

$(printf '\033[1;32m')PREPARACAO CONCLUIDA. NADA foi gravado no SSD.$(printf '\033[0m')

Confira acima, no resultado do 05-check:
  * tres linhas OK nos firmwares
  * enable -> ready e MN='MN-5236'
Se aparecer 'BAR0 ja le 0xFFFF...' ou erro ao abrir o dispositivo: desligue o PC, corte a
energia por 30 s, de boot no Live de novo e rode este script outra vez.

Se estiver tudo certo e voce aceita APAGAR O SSD, rode:
  cd $(dirname "$(readlink -f "$0")") && ./netac-arch-live.sh run

Antes do 'run': copie para um pendrive o que quiser guardar (a sessao Live perde tudo ao desligar):
  $REPO_DIR/logs/
EOF
}

modo_run() {
    [ -d "$REPO_DIR" ] || die "Rode primeiro ./netac-arch-live.sh (sem argumentos)."
    etapa "06 - Gravacao (APAGA O SSD)"
    roda_script 06-run.sh
    cat <<EOF

Proximo passo: copie os logs ($REPO_DIR/logs/) para um pendrive, DESLIGUE o PC,
corte a energia (chave da fonte) por ~30 s, ligue, de boot no Live e rode:
  ./netac-arch-live.sh pos
EOF
}

modo_pos() {
    checa_rede
    instala_deps
    mkdir -p "$WORKDIR"
    clona_pinado "$REPO_URL" "$REPO_DIR" "$REPO_COMMIT"
    etapa "07 - Verificacao pos power-cycle (somente leitura)"
    roda_script 07-verificar-pos-power-cycle.sh
}

modo_desfazer() {
    [ -d "$REPO_DIR" ] || die "Repositorio nao encontrado em $REPO_DIR."
    roda_script desfazer-vfio.sh
}

case "${1:-preparar}" in
    preparar|"") modo_preparar ;;
    run)         modo_run ;;
    pos)         modo_pos ;;
    desfazer)    modo_desfazer ;;
    -h|--help|help) sed -n '2,24p' "$0" ;;
    *) die "Modo desconhecido: $1 (use: preparar | run | pos | desfazer)" ;;
esac
