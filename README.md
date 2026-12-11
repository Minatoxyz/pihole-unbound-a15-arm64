# Pi-hole + Unbound (Android 15 ARM64) — Módulo Magisk

Módulo **Magisk** que roda um **Pi-hole** completo com **Unbound** como resolvedor
recursivo (com DNSSEC) dentro de um chroot **Alpine Linux aarch64** no próprio
Android. O bloqueio de anúncios/rastreadores acontece em todo o aparelho, sem VPN,
via `iptables`/`ip6tables`.

- **Pi-hole**: DNS na porta `53` e painel web em `127.0.0.1:8080`
- **Unbound**: resolvedor recursivo em `127.0.0.1:5335` (DNSSEC, sem encaminhadores externos)
- **Somente loopback**: DNS e painel não ficam expostos via Wi-Fi/dados móveis

## Recursos

- Bloqueio de anúncios e rastreamento em todo o sistema (sem app de VPN).
- Redirecionamento de DNS (`:53`) de todos os apps para o Pi-hole via `iptables`,
  com regras próprias (`PIHOLE_*`) que não mexem nas chains do `netd`.
- Proteção contra vazamento: DNS externo às portas `53`/`5335`/`8080` bloqueado e
  **DoT/DoQ (`853`) rejeitados**.
- **Hotspot / tethering USB**: DNS dos clientes redirecionado para o Pi-hole (DNAT).
- **DNS Privado do Android** desativado automaticamente para não furar o bloqueio e
  restaurado ao desinstalar.
- Lista base **StevenBlack** + regex anti-script/tracking, atualizadas pelo `gravity`.
- **Auto-atualização semanal** (somente Wi-Fi + carregando): `root.hints`, Core/Web
  (git) e binário do FTL. `gravity` é renovado a cada 7 dias.
- Senha web gerada automaticamente na instalação e suporte a **2FA/TOTP**.
- **Fail-open**: se os serviços falharem, o redirecionamento é removido para não
  deixar o aparelho sem DNS.
- Wrapper `pihole` no shell do Android (`pihole -g`, `pihole status`, etc.) e um
  `sudo` mínimo quando o sistema não tem um.
- `pihole logs` / `pihole diag`: gera relatório de diagnóstico em `Download`.

## Requisitos

- Android **15 (SDK 35)** ou superior, **arm64-v8a**.
- Root via **Magisk** (20.4+), instalando pelo app gerenciador de root (BOOTMODE).
- Pelo menos **768 MB livres** em `/data`.
- Conexão com a internet durante a instalação (baixa o minirootfs Alpine).

## Instalação

1. Instale o `.zip` pelo app do Magisk (Módulos → Instalar a partir do armazenamento).
2. A instalação baixa o Alpine, instala Pi-hole + Unbound e gera o `gravity.db`
   (pode demorar alguns minutos).
3. Ao final, a **senha do painel** aparece no log de instalação
   (`- Senha web: ...`). Guarde-a.
4. **Reinicie** o aparelho.

## Acesso

- Painel web: `http://127.0.0.1:8080/admin` (no navegador do próprio aparelho).
- A senha pode ser redefinida pelo **botão Ação** do módulo (ver abaixo).

## Botão Ação (teclas de volume)

O `action.sh` responde às teclas de volume:

- **Vol+** — Atualizar (root.hints, Core/Web, FTL e Gravity).
- **Vol- (toque curto)** — Pausar/retomar o bloqueio por 5 minutos.
- **Vol- (segurar >1,5 s ou toque duplo)** — Gera nova senha do painel e desativa o 2FA.

## Atualizações e manutenção

- Auto-atualização semanal automática quando há Wi-Fi e o aparelho está carregando.
- Para atualizar manualmente: **Vol+** no botão Ação, ou `pihole -up`/`pihole updatechecker`.
- Logs do serviço em `/data/adb/pihole/log/`.

## Desinstalação

Remova pelo app do Magisk. O `uninstall.sh` remove o chroot, as regras de firewall,
as credenciais e **restaura o modo do DNS Privado** que estava ativo antes.

## Compatibilidade e testes

Testado no **POCO X3 NFC** rodando a **ROM Murena, Android 15**.

## Créditos

Desenvolvido com suporte de **Claude** e **Gemini** na concepção, revisão e
depuração do código.

## Versão

- **v1.5** (versionCode 6) — ver página de *Releases* para o `.zip` instalável.
