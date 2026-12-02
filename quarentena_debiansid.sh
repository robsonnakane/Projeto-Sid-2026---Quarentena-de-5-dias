#!/bin/bash

# Arquivo permanente para cache de datas (evita consultas repetidas à rede)
ARQUIVO_CACHE="$HOME/.config/quarentena_changelog_cache.txt"
mkdir -p "$(dirname "$ARQUIVO_CACHE")"
touch "$ARQUIVO_CACHE"

# Cores para o terminal
VERDE='\033[0;32m'
AMARELO='\033[1;33m'
VERMELHO='\033[0;31m'
AZUL='\033[0;34m'
SEM_COR='\033[0m'

# Valida modo de execução para o UNHOLD (liberação)
MODO_EXECUCAO=false
if [ "$1" == "--executar" ]; then
    MODO_EXECUCAO=true
fi

if ! command -v apt-listbugs &> /dev/null; then
    echo -e "${VERMELHO}❌ Erro: apt-listbugs não está instalado.${SEM_COR}"
    exit 1
fi

# Função para aplicar hold/unhold em bloco na família systemd
aplicar_marca() {
    local acao="$1"
    local pkg="$2"

    if [[ "$pkg" == *systemd* ]] || [[ "$pkg" == *udev* ]]; then
        local familia_systemd
        familia_systemd=$(dpkg-query -W -f='${Package} ${Source}\n' | awk '$2 ~ /^systemd/ {print $1}')
        if [ -n "$familia_systemd" ]; then
            sudo apt-mark "$acao" $familia_systemd
            return
        fi
    fi
    sudo apt-mark "$acao" "$pkg"
}

# 1. Captura pacotes da fila de upgrade e pacotes em hold
fila_upgrade=$(sudo apt-get -s dist-upgrade | awk '/^Inst/ {print $2}')
pacotes_em_hold=$(apt-mark showhold)

# Combina as duas listas removendo duplicatas
todos_pacotes=$(echo -e "${fila_upgrade}\n${pacotes_em_hold}" | sort -u | sed '/^$/d')

if [ -z "$todos_pacotes" ]; then
    echo -e "${VERDE}✓ Nenhum pacote pendente e nenhum pacote em hold!${SEM_COR}"
    exit 0
fi

echo -e "\n${AZUL}======================================================================"
echo -e "🛡️ SISTEMA DE QUARENTENA AUTOMÁTICA ATIVO"
echo -e "• Bugs ou Quarentena < 5 dias ➔ HOLD AUTOMÁTICO"
if [ "$MODO_EXECUCAO" = true ]; then
    echo -e "• Quarentena concluída ➔ UNHOLD AUTOMÁTICO"
else
    echo -e "• Quarentena concluída ➔ MODO SIMULAÇÃO (Use --executar para liberar)"
fi
echo -e "======================================================================${SEM_COR}"

# 2. Monta lista única de alvos e faz UMA ÚNICA consulta na rede à BTS do Debian
lista_alvos_bts=()
for pkg in $todos_pacotes; do
    lista_alvos_bts+=("$pkg")
    if [[ "$pkg" == linux-image-* ]] || [[ "$pkg" == linux-headers-* ]]; then
        lista_alvos_bts+=("src:linux")
    elif [[ "$pkg" == *systemd* ]] || [[ "$pkg" == *udev* ]]; then
        lista_alvos_bts+=("src:systemd")
    fi
done

# Remove duplicatas da lista de consulta
mapfile -t alvos_unicos < <(printf "%s\n" "${lista_alvos_bts[@]}" | sort -u)

echo -e "${AZUL}🔍 Consultando BTS do Debian em lote único (${#alvos_unicos[@]} alvos)...${SEM_COR}"

tentativas=1
max_tentativas=3
saida_bugs_global=""
falha_rede_bts=false

while [ $tentativas -le $max_tentativas ]; do
    tempo_limite=$(( 15 + (tentativas * 15) ))
    saida_bugs_global=$(timeout "$tempo_limite" apt-listbugs list "${alvos_unicos[@]}" 2>/dev/null)
    status_timeout=$?

    if [ $status_timeout -eq 124 ]; then
        echo -e "${AMARELO}⚠️ Consulta em lote demorou mais de ${tempo_limite}s (Tentativa $tentativas/$max_tentativas)...${SEM_COR}"
        tentativas=$((tentativas + 1))
        sleep 3
    else
        break
    fi
done

if [ $status_timeout -eq 124 ]; then
    falha_rede_bts=true
    echo -e "${VERMELHO}❌ Falha de comunicação com a BTS do Debian após $max_tentativas tentativas. Modo preventivo ativado.${SEM_COR}"
fi

# Captura o timestamp atual
data_atual_s=$(date +%s)

# 3. Processa cada pacote localmente (instantâneo, sem novas chamadas à BTS)
for pacote in $todos_pacotes; do
    echo "----------------------------------------------------------------------"
    pacotes_em_hold_atual=$(apt-mark showhold)
    estado_hold="Não"
    if echo "$pacotes_em_hold_atual" | grep -q "^$pacote$" ; then
        estado_hold="Sim"
    fi

    versao_atual=$(dpkg-query -W -f='${Version}' "$pacote" 2>/dev/null)
    versao_nova=$(apt-cache policy "$pacote" | grep "Candidato:" | awk '{print $2}')

    if [ "$estado_hold" == "Sim" ]; then
        echo -e "${AMARELO}📦 Pacote: $pacote (Status: EM HOLD)${SEM_COR}"
    else
        echo -e "${AZUL}📦 Pacote: $pacote (Status: Na fila de Upgrade)${SEM_COR}"
    fi

    if [ "$versao_atual" == "$versao_nova" ] || [ -z "$versao_nova" ]; then
        echo "• Versão estável/instalada: $versao_atual (Última disponível)"
        versao_alvo=$versao_atual
    else
        echo "• Transição de versão: $versao_atual ➔ $versao_nova"
        versao_alvo=$versao_nova
    fi

    # --- Cálculo dinâmico via Changelog Oficial (com Timeout, Fallback e Cache) ---
    diferenca_dias=0
    chave_cache="${pacote}_${versao_alvo}"
    data_pacote=$(grep "^${chave_cache} " "$ARQUIVO_CACHE" | cut -d ' ' -f2-)

    if [ -z "$data_pacote" ]; then
        data_pacote=$(timeout 10 apt-get changelog "${pacote}=${versao_alvo}" 2>/dev/null | grep -E '^ --' | head -n 1 | sed 's/.*>  //')

        if [ -z "$data_pacote" ]; then
            data_pacote=$(date -R)
            echo -e "• ${AMARELO}ℹ️ Sem changelog remoto (ou timeout); iniciando quarentena pela data local.${SEM_COR}"
        fi

        echo "${chave_cache} ${data_pacote}" >> "$ARQUIVO_CACHE"
    fi

    if [ -n "$data_pacote" ]; then
        timestamp_pacote=$(date -d "$data_pacote" +%s 2>/dev/null)
        if [ -n "$timestamp_pacote" ]; then
            diferenca_dias=$(( (data_atual_s - timestamp_pacote) / 86400 ))
            if [ $diferenca_dias -lt 0 ]; then
                diferenca_dias=0
            fi
        fi
    fi

    echo -e "• Idade da versão instalada/candidata: ${AMARELO}$diferenca_dias dias${SEM_COR}"

    # Se a consulta global falhou por timeout, segura todos os pacotes por precaução
    if [ "$falha_rede_bts" = true ]; then
        echo -e "• Status de Bugs: ${VERMELHO}❌ Sem resposta da BTS do Debian.${SEM_COR}"
        echo -e "• Ação: ${VERMELHO}Mantendo/Aplicando HOLD preventivo.${SEM_COR}"
        aplicar_marca hold "$pacote" &>/dev/null
        continue
    fi

    # Filtra localmente na saída global os bugs referentes ao pacote (ou ao seu pacote-fonte)
    padrao_busca="^${pacote}[[:space:]]| - ${pacote}:"
    if [[ "$pacote" == linux-image-* ]] || [[ "$pacote" == linux-headers-* ]]; then
        padrao_busca+="|^src:linux[[:space:]]| - linux:"
    elif [[ "$pacote" == *systemd* ]] || [[ "$pacote" == *udev* ]]; then
        padrao_busca+="|^src:systemd[[:space:]]| - systemd:"
    fi

    # Extrai o bloco de bugs deste pacote da resposta global
    bugs_pacote=$(echo "$saida_bugs_global" | grep -E "$padrao_busca")
    linhas_impeditivas=$(echo "$bugs_pacote" | grep -E "Pendente|Encaminhado")
    linhas_resolvidas=$(echo "$bugs_pacote" | grep -E "Resolvido")

    if [ -n "$linhas_impeditivas" ]; then
        echo -e "• Status de Bugs: ${VERMELHO}⚠️ BLOQUEADO! Encontrado status Pendente/Encaminhado.${SEM_COR}"
        if [ "$estado_hold" == "Sim" ]; then
            echo -e "• Ação: ${VERDE}Mantido em hold com sucesso (Sistema protegido).${SEM_COR}"
        else
            echo -e "• Ação: ${VERMELHO}⚠️ BUG CRÍTICO DETECTADO! Aplicando HOLD urgente...${SEM_COR}"
            aplicar_marca hold "$pacote"
        fi
    else
        if [ -n "$linhas_resolvidas" ]; then
            echo -e "• Status de Bugs: ${VERDE}✅ Bugs listados constam como [Resolvido].${SEM_COR}"
        else
            echo -e "• Status de Bugs: ${VERDE}✅ Nenhum bug ativo listado no apt-listbugs.${SEM_COR}"
        fi

        # Critério de liberação por tempo
        if [ "$diferenca_dias" -ge 5 ]; then
            if [ "$estado_hold" == "Sim" ]; then
                if [ "$MODO_EXECUCAO" = true ]; then
                    echo -e "• Ação: ${VERDE}Quarentena concluída e sem bugs ativos. Executando UNHOLD...${SEM_COR}"
                    aplicar_marca unhold "$pacote"
                else
                    echo -e "• Ação Simulada: [SIMULAÇÃO] Quarentena concluída. Executaria UNHOLD para: $pacote"
                fi
            else
                echo -e "• Ação: Livre para atualizar normalmente."
            fi
        else
            dias_restantes=$(( 5 - diferenca_dias ))
            if [ "$estado_hold" == "Sim" ]; then
                echo -e "• Ação: ${AMARELO}Mantido em hold (Quarentena incompleta: faltam $dias_restantes dias).${SEM_COR}"
            else
                echo -e "• Ação: ${AMARELO}⏳ Quarentena incompleta ($diferenca_dias/5 dias). Aplicando HOLD temporal...${SEM_COR}"
                aplicar_marca hold "$pacote"
            fi
        fi
    fi
done
echo "----------------------------------------------------------------------"
