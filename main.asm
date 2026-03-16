; Fecha: 15/02/2026
; Author: Cristian Palala
;
; Reloj HH:MM / Fecha DD:MM / Alarma HH:MM con 4 displays multiplexados
;
; Displays 
;   Modo hora  (view_mode=0): PC3=min_u PC2=min_d PC4=hr_u  PC5=hr_d
;   Modo fecha (view_mode=1): PC3=mo_u  PC2=mo_d  PC4=day_u PC5=day_d
;   Modo alarma(view_mode=2): PC3=am_u  PC2=am_d  PC4=ah_u  PC5=ah_d
;
; Botones
;   D12 (PB4) -> Cicla view_mode: hora->fecha->alarma->hora
;               Solo fuera de config_mode
;   D8  (PB0) -> Si alarm_active=1: apaga alarma
;               Si no: entra/sale config del modo activo
;   A1  (PC1) -> Config hora/alarma: incrementa HORAS
;               Config fecha:      incrementa DIAS
;   A0  (PC0) -> Config hora/alarma: incrementa MINUTOS
;               Config fecha:      incrementa MES
;
; LEDs / Buzzer
;   D7  (PD7) -> Parpadea siempre (~500ms); fijo encendido en config_mode
;   D9  (PB1) -> ON unicamente en view_mode=2 (modo alarma)
;   D11 (PB3) -> ON en modo fecha (view_mode=1)
;   D10 (PB2) -> Buzzer activo cuando alarm_active=1
;
; Variables SRAM 
;   0x0100  config_mode  : 0=normal, 1=configurando
;   0x0101  last_pinb    : ultimo estado PINB
;   0x0102  blink_count  : overflows parpadeo PD7
;   0x0103  view_mode    : 0=hora, 1=fecha, 2=alarma
;   0x0104  day_u
;   0x0105  day_d
;   0x0106  month_u
;   0x0107  month_d
;   0x0108  debounce_pb0
;   0x0109  debounce_pb4
;   0x010A  portb_shadow
;   0x010B  alarm_active  : 0=sin alarma, 1=sonando
;   0x010C  alarm_hr_u
;   0x010D  alarm_hr_d
;   0x010E  alarm_min_u
;   0x010F  alarm_min_d
;   0x0110  alarm_enabled : 0=no configurada, 1=habilitada


.include "m328PBdef.inc"

; registros de trabajo
.def temp          = r16   ; registro de uso general temporal
.def counter_sec   = r18   ; contador de segundos (0-59)
.def counter_min_u = r22   ; digito unidades de los minutos (0-9)
.def counter_min_d = r23   ; digito decenas de los minutos (0-5)
.def counter_hr_u  = r25   ; digito unidades de las horas (0-9)
.def counter_hr_d  = r24   ; digito decenas de las horas (0-2)
.def timer_count   = r19   ; contador auxiliar para generar 1 segundo
.def last_pinc     = r20   ; ultimo estado leido de PINC (para detectar flancos)
.def display_flag  = r21   ; indica cual de los 4 displays toca encender (0-3)

; TABLA DE VECTORES DE INTERRUPCION
.org 0x0000
    rjmp RESET              ; vector de reset: arranca aqui al encender
.org 0x0006
    rjmp ISR_PCINT0         ; vector PCINT0: cambio en PB0 (boton D8)
.org 0x0008
    rjmp ISR_PCINT1         ; vector PCINT1: cambio en PC0 o PC1 (botones A0/A1)
.org 0x001A
    rjmp ISR_TIMER1_COMPA   ; vector Timer1 CTC: dispara cada 5ms (multiplexado)
.org 0x0020
    rjmp ISR_TIMER0_OVF     ; vector Timer0 overflow: dispara cada ~16ms (base de tiempo)

; TABLAS DE DATOS EN FLASH

.org 0x0200
;multiplexado de displays
table7seg:
    .DB 0x3F, 0x0A, 0x5D, 0x5B, 0x6A, 0x73, 0x77, 0x1A, 0x7F, 0x7A
;dias por cada mes
max_days:
    .DB 0, 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31, 0

.org 0x0240
RESET:
    ; Apagar UART0 explicitamente 
    ldi temp, 0x00
    sts UCSR0B, temp

    ldi temp, HIGH(RAMEND)
    out SPH, temp
    ldi temp, LOW(RAMEND)
    out SPL, temp

    ldi ZH, 0x01            ; parte alta del puntero = 0x01
    ldi ZL, 0x00            ; parte baja del puntero = 0x00  Z = 0x0100
    ldi temp, 0x00          ; valor a escribir: cero
SRAM_CLEAR:
    st Z+, temp             ; guardar 0 en [Z] y avanzar Z
    cpi ZL, 0x11            ; comparar parte baja con 0x11 (llegar a 0x0111)
    brne SRAM_CLEAR         ; si no llego, seguir limpiando

    ; Limpiar tambien los registros que actuan como contadores
    clr counter_sec
    clr counter_min_u
    clr counter_min_d
    clr counter_hr_u
    clr counter_hr_d
    clr timer_count
    clr display_flag
    ldi last_pinc, 0xFF     ; asumir todos los pines sueltos al inicio

    ; Inicializar last_pinb = 0xFF (todos los botones sueltos)
    ldi temp, 0xFF
    sts 0x0101, temp

    ; La fecha arranca en dia 1, mes 1 (01/01)
    ldi temp, 1
    sts 0x0104, temp         ; day_u   = 1
    sts 0x0106, temp         ; month_u = 1

    ; Configurar PORTB 
    ; DDRx: bit=1 -> salida | bit=0 -> entrada
    ; PB1 (D9)  = salida (LED modo alarma)
    ; PB2 (D10) = salida (buzzer)
    ; PB3 (D11) = salida (LED modo fecha)
    ; PB0 (D8)  = entrada (boton config)
    ; PB4 (D12) = entrada (boton ciclar modo)
    ldi temp, 0b00001110
    out DDRB, temp

    ; Activar pull-ups internos en PB0 y PB4.
    ldi temp, 0b00010001
    out PORTB, temp
    sts 0x010A, temp         ; guardar copia en portb_shadow (SRAM)

    ; Configurar PORTC
    ; PC2 (display 1), PC3 (display 0), PC4 (display 2), PC5 (display 3) = salidas
    ; PC0 (A0) y PC1 (A1) = entradas con pull-up (botones de incremento)
    ldi temp, 0b00111100
    out DDRC, temp
    ldi temp, 0b00001011     ; pull-ups en PC0 y PC1; displays apagados
    out PORTC, temp

    ; Configurar PORTD 
    ; Todo PORTD son salidas (7 segmentos del display)
    ; PD7 arranca apagado porque el parpadeo empieza de inmediato
    ldi temp, 0b11111111
    out DDRD, temp
    ldi temp, 0b00000000
    out PORTD, temp

    ; Configurar Timer0
    ; Prescaler 1024: el timer cuenta 1 tick cada 1024 ciclos de reloj.
    ; Con cristal de 16 MHz: 16.000.000 / 1024 / 256 = ~61 Hz
    ; -> overflow cada ~16.4 ms
    ; CS02 y CS00 activos = prescaler 1024
    ldi temp, (1<<CS02)|(1<<CS00)
    out TCCR0B, temp
    ; Habilitar interrupcion por overflow de Timer0
    ldi temp, (1<<TOIE0)
    sts TIMSK0, temp

    ; Configurar Timer1 en modo CTC 
    ; CTC (Clear Timer on Compare): cuenta hasta OCR1A y genera interrupcion.
    ; Prescaler 8 y OCR1A = 9999:
    ;   16.000.000 / 8 / 10.000 = 200 Hz -> interrupcion cada 5 ms
    ; Esta frecuencia maneja el multiplexado de los 4 displays:
    ;   200 Hz / 4 displays = 50 Hz por display (invisible para el ojo)
    ldi temp, 0x00
    sts TCCR1A, temp
    ldi temp, (1<<WGM12)|(1<<CS11)  ; modo CTC + prescaler 8
    sts TCCR1B, temp
    ldi temp, HIGH(9999)
    sts OCR1AH, temp
    ldi temp, LOW(9999)
    sts OCR1AL, temp
    ; Habilitar interrupcion por comparacion de Timer1
    ldi temp, (1<<OCIE1A)
    sts TIMSK1, temp

    ; Configurar interrupciones de cambio de pin (PCINT) 
    ; Las PCINT disparan cuando cualquier pin habilitado cambia de estado.
    ; PCIE0 habilita el grupo del puerto B
    ; PCIE1 habilita el grupo del puerto C
    ldi temp, (1<<PCIE0)|(1<<PCIE1)
    sts PCICR, temp
    ; Dentro del grupo B, solo habilitar PB0 (boton D8)
    ldi temp, (1<<PCINT0)
    sts PCMSK0, temp
    ; Dentro del grupo C, habilitar PC0 (A0) y PC1 (A1)
    ldi temp, (1<<PCINT8)|(1<<PCINT9)
    sts PCMSK1, temp

    ; Habilitar interrupciones globales
    sei

; MAIN LOOP
; El loop principal solo hace una cosa: detectar cuando se
; presiona PB4 (D12) para ciclar el modo de vista.
; Todo lo demas pasa en las interrupciones.
MAIN_LOOP:
    ; Revisar si el antirebote de PB4 ya llego a cero.
    ; Mientras sea distinto de cero, el boton esta bloqueado.
    lds r16, 0x0109          ; leer debounce_pb4 desde SRAM
    tst r16                  ; hacer AND consigo mismo para actualizar bandera zero
    brne MAIN_LOOP           ; si no es cero, volver a esperar

    ; sbis: "skip if bit set" - salta la siguiente instruccion si el bit esta en 1
    ; PB4=1 significa que el boton esta suelto > volver al inicio del loop
    sbis PINB, 4
    rjmp DO_PB4              ; PB4=0 -> boton presionado -> procesar
    rjmp MAIN_LOOP

;  Procesamiento del boton PB4 
DO_PB4:
    ; Cargar el contador de antirebote para bloquear el boton ~245ms
    ; (15 overflows de Timer0 x 16.4ms = ~246ms)
    ldi r16, 15
    sts 0x0109, r16

    ; Si estamos configurando algo, ignorar el boton de ciclar modo.
    lds r16, 0x0100          ; leer config_mode
    tst r16
    brne MAIN_LOOP           ; si config_mode != 0, ignorar

    ; Ciclar view_mode: 0 -> 1 -> 2 -> 0
    lds r16, 0x0103          ; leer view_mode actual
    inc r16                  ; incrementar
    cpi r16, 3               ; comparar con 3
    brlo SET_VIEW            ; si es menor (0,1,2) -> guardar directamente
    ldi r16, 0               ; si llego a 3 ->  0
SET_VIEW:
    sts 0x0103, r16          ; guardar nuevo view_mode

    ; Actualizar los LEDs indicadores segun el modo nuevo.
    ; Se usa portb_shadow porque no se puede leer-modificar-escribir
    ; PORTB directamente de forma segura con bits individuales en
    ; codigo condicional; el shadow actua como copia editable en SRAM.
    ;
    ; Primero apagar ambos LEDs indicadores:
    ;   PB3 (D11) = bit 3 | PB1 (D9) = bit 1
    ;   La mascara 0b11110101 pone a 0 los bits 3 y 1 sin tocar los demas
    lds r16, 0x010A
    andi r16, 0b11110101     ; apagar PB3 y PB1
    sts 0x010A, r16

    ; Evaluar el modo nuevo para encender el LED correspondiente
    lds r16, 0x0103
    cpi r16, 1               ; modo fecha?
    brne CHK_ALARM_MODE
    lds r16, 0x010A
    ori r16, 0b00001000      ; encender PB3 (D11) con OR del bit 3
    sts 0x010A, r16
    rjmp PB4_DONE

CHK_ALARM_MODE:
    cpi r16, 2               ; modo alarma?
    brne PB4_DONE
    lds r16, 0x010A
    ori r16, 0b00000010      ; encender PB1 (D9) con OR del bit 1
    sts 0x010A, r16

PB4_DONE:
	;no puede escribir en SRAM directamente, por eso se paso por un registro primero.
    lds r16, 0x010A
    out PORTB, r16
    rjmp MAIN_LOOP

; ISR TIMER1 COMPA - Multiplexado de 4 displays a 200Hz
; Cada 5ms esta ISR enciende uno de los 4 displays en rotacion.
ISR_TIMER1_COMPA:
    ; Guardar contexto completo antes de tocar cualquier registro.
    ; Si no se hace esto, al retornar el programa principal
    ; encontraria sus registros con valores incorrectos.
    push temp
    in temp, SREG
    push temp
    push ZH
    push ZL
    push r0
    push r26

    ; BLANKING: apagar todo antes de cambiar de display .
    ldi temp, 0x00
    out PORTD, temp          ; apagar todos los segmentos
    in temp, PORTC
    andi temp, 0b11000011    ; poner a 0 los bits PC2-PC5 (transistores selectores)
    out PORTC, temp

    ; Leer view_mode para saber que datos mostrar en este ciclo
    lds r26, 0x0103

    ; Seleccionar que display toca encender ahora.
    ; display_flag cicla: 0 -> 1 -> 2 -> 3 -> 0
    cpi display_flag, 0
    breq MUX_SLOT0
    cpi display_flag, 1
    breq MUX_SLOT1
    cpi display_flag, 2
    breq MUX_SLOT2
    rjmp MUX_SLOT3           ; si no es 0, 1 ni 2, es 3

; SLOT 0: display de unidades de minutos / unidades de mes / unidades de min alarma 
MUX_SLOT0:
    ; Activar transistor selector PC3 (display 0)
    in temp, PORTC
    ori temp, 0b00001000     ; poner en 1 el bit PC3
    out PORTC, temp

    ; Decidir que digito mostrar segun view_mode
    cpi r26, 1
    breq S0_FECHA
    cpi r26, 2
    breq S0_ALARMA
    mov r26, counter_min_u   ; modo hora: unidades de minutos (registro, acceso con mov)
    rjmp S0_SHOW
S0_FECHA:
    lds r26, 0x0106          ; modo fecha: unidades de mes (SRAM, acceso con lds)
    rjmp S0_SHOW
S0_ALARMA:
    lds r26, 0x010E          ; modo alarma: unidades de minutos de alarma

S0_SHOW:
	;leer el patron desde la flash con lpm
    ldi ZH, HIGH(table7seg<<1)
    ldi ZL, LOW(table7seg<<1)
    add ZL, r26              ; Z = direccion de table7seg + digito
    ldi temp, 0
    adc ZH, temp             ; propagar el carry si ZL desbordó
    lpm r0, Z                ; leer patron de segmentos desde Flash a r0
    out PORTD, r0            ; mandar patron a los segmentos del display
    ldi display_flag, 1      ; el proximo slot sera el 1
    rjmp END_MUX

; SLOT 1: display de decenas de minutos / decenas de mes / decenas de min alarma 
MUX_SLOT1:
    in temp, PORTC
    ori temp, 0b00000100     ; activar PC2 (display 1)
    out PORTC, temp
    cpi r26, 1
    breq S1_FECHA
    cpi r26, 2
    breq S1_ALARMA
    mov r26, counter_min_d   ; modo hora: decenas de minutos
    rjmp S1_SHOW
S1_FECHA:
    lds r26, 0x0107          ; modo fecha: decenas de mes
    rjmp S1_SHOW
S1_ALARMA:
    lds r26, 0x010F          ; modo alarma: decenas de minutos de alarma
S1_SHOW:
    ldi ZH, HIGH(table7seg<<1)
    ldi ZL, LOW(table7seg<<1)
    add ZL, r26
    ldi temp, 0
    adc ZH, temp
    lpm r0, Z
    out PORTD, r0
    ldi display_flag, 2      ; el proximo slot sera el 2
    rjmp END_MUX

; SLOT 2: display de unidades de horas / unidades de dia / unidades de hr alarma 
MUX_SLOT2:
    in temp, PORTC
    ori temp, 0b00010000     ; activar PC4 (display 2)
    out PORTC, temp
    cpi r26, 1
    breq S2_FECHA
    cpi r26, 2
    breq S2_ALARMA
    mov r26, counter_hr_u    ; modo hora: unidades de horas
    rjmp S2_SHOW
S2_FECHA:
    lds r26, 0x0104          ; modo fecha: unidades de dia
    rjmp S2_SHOW
S2_ALARMA:
    lds r26, 0x010C          ; modo alarma: unidades de horas de alarma
S2_SHOW:
    ldi ZH, HIGH(table7seg<<1)
    ldi ZL, LOW(table7seg<<1)
    add ZL, r26
    ldi temp, 0
    adc ZH, temp
    lpm r0, Z
    out PORTD, r0
    ldi display_flag, 3      ; el proximo slot sera el 3
    rjmp END_MUX

;  SLOT 3: display de decenas de horas / decenas de dia / decenas de hr alarma 
MUX_SLOT3:
    in temp, PORTC
    ori temp, 0b00100000     ; activar PC5 (display 3)
    out PORTC, temp
    cpi r26, 1
    breq S3_FECHA
    cpi r26, 2
    breq S3_ALARMA
    mov r26, counter_hr_d    ; modo hora: decenas de horas
    rjmp S3_SHOW
S3_FECHA:
    lds r26, 0x0105          ; modo fecha: decenas de dia
    rjmp S3_SHOW
S3_ALARMA:
    lds r26, 0x010D          ; modo alarma: decenas de horas de alarma
S3_SHOW:
    ldi ZH, HIGH(table7seg<<1)
    ldi ZL, LOW(table7seg<<1)
    add ZL, r26
    ldi temp, 0
    adc ZH, temp
    lpm r0, Z
    out PORTD, r0
    clr display_flag         ; reiniciar a slot 0 para el proximo ciclo

END_MUX:
    ; Restaurar contexto en orden inverso al que fue guardado.
    pop r26
    pop r0
    pop ZL
    pop ZH
    pop temp
    out SREG, temp           ; restaurar registro de estado
    pop temp
    reti                     ; retornar y reactivar interrupciones globales


; ISR TIMER0 OVF - Base de tiempo, parpadeo PD7 y buzzer
; Se dispara cada ~16.4ms. Tiene cuatro tareas en orden:
;   1. Decrementar contadores de antirebote
;   2. Controlar el parpadeo del LED PD7
;   3. Controlar el buzzer de alarma
;   4. Contar el tiempo (segundos, minutos, horas)
ISR_TIMER0_OVF:
    push temp
    in temp, SREG
    push temp
    push r26

    ; TAREA 1: Decrementar antirebotes
    ; Cada overflow reduce el contador en 1. Cuando llega a 0,
    ; Se usa tst para revisar si es cero (actualiza bandera zero)
    ; y breq para saltar si es cero.
    lds r26, 0x0108          ; leer debounce_pb0
    tst r26
    breq DEC_DB4             ; si ya es 0, saltar al siguiente
    dec r26                  ; decrementar
    sts 0x0108, r26          ; guardar de vuelta
DEC_DB4:
    lds r26, 0x0109          ; leer debounce_pb4
    tst r26
    breq DO_PD7_BLINK
    dec r26
    sts 0x0109, r26

    ; TAREA 2: Parpadeo del LED PD7 
    ; El comportamiento depende de config_mode:
    ;   config_mode=0 (normal): parpadeo lento cada 30 overflows (491ms)
    ;   config_mode=1 (config): LED fijo encendido ( se esta configurando)
DO_PD7_BLINK:
    lds r26, 0x0100          ; leer config_mode
    tst r26
    breq BLINK_NORMAL        ; si es 0, ir al parpadeo normal

    ; En config_mode=1: forzar PD7 encendido y resetear el contador.
    ; El reset evita que al salir de config el LED parpadee
    ; casi de inmediato en vez de esperar el ciclo completo.
    ldi r26, 0
    sts 0x0102, r26          ; blink_count = 0
    in r26, PORTD
    ori r26, (1<<7)          ; poner en 1 el bit 7 (PD7) sin tocar los demas
    out PORTD, r26
    rjmp CHK_BUZZER

BLINK_NORMAL:
    ; Incrementar blink_count y alternar el LED cuando llega a 30
    lds r26, 0x0102
    inc r26
    sts 0x0102, r26
    cpi r26, 30              ; 30 overflows * 16.4ms = 491ms
    brsh DO_TOGGLE           ; brsh: salta si mayor o igual
    rjmp CHK_BUZZER

DO_TOGGLE:
    ldi r26, 0
    sts 0x0102, r26          ; reiniciar contador de parpadeo.
    in r26, PORTD
    ldi temp, (1<<7)         ; mascara: solo bit 7
    eor r26, temp            
    out PORTD, r26

    ; TAREA 3: Buzzer de alarma 
    ; Si alarm_active=1, alternar PB2 cada overflow (~16ms).

CHK_BUZZER:
    lds r26, 0x010B          ; leer alarm_active
    tst r26
    breq DO_TICK             ; si es 0, no hay alarma -> ir a contar tiempo
    in r26, PORTB            ; leer estado actual del puerto B
    ; si el bit 2 (PB2) esta en 0 (buzzer apagado), saltar BUZ_OFF y encender
    ; si el bit 2 (PB2) esta en 1 (buzzer encendido), no saltar e ir a BUZ_OFF
    sbrc r26, 2
    rjmp BUZ_OFF
    sbi PORTB, 2             ; encender buzzer
    rjmp DO_TICK
BUZ_OFF:
    cbi PORTB, 2             ; apagar buzzer

    ; TAREA 4: Conteo de tiempo
    ; El reloj se pausa mientras se esta configurando algo.
DO_TICK:
    lds r26, 0x0100          ; leer config_mode
    tst r26
    breq DO_TICK_NOW
    rjmp END_T0              ; si config_mode=1, salir sin contar

DO_TICK_NOW:
    ; Cada overflow son ~16.4ms. Se necesitan 61 overflows = aprox 1 segundo (61 * 16.4ms = 1000ms).
    inc timer_count
    ldi temp, 61
    cp timer_count, temp     ; cp: compara sin guardar resultado, solo actualiza banderas
    brsh SKIP_T1             ; brsh: salta si timer_count >= 61
    rjmp END_T0
SKIP_T1:
    clr timer_count          ; reiniciar el contador de overflows

    ; Incrementar los segundos
    inc counter_sec
    ldi temp, 60
    cp counter_sec, temp
    brsh SKIP_T2
    rjmp END_T0              ; si counter_sec < 60, todavia no completo un minuto
SKIP_T2:
    clr counter_sec          ; reiniciar segundos: paso un minuto completo

    ;  Verificar si debe activar la alarma
    ; Solo si: alarm_enabled=1 Y alarm_active=0 (no esta sonando ya)
    ; Y los 4 digitos de la alarma coinciden con la hora actual
    lds r26, 0x0110          ; leer alarm_enabled
    tst r26
    breq INC_MIN             ; si no esta habilitada, saltar a incrementar minutos
    lds r26, 0x010B          ; leer alarm_active
    tst r26
    brne INC_MIN             ; si ya esta sonando, no disparar de nuevo

    ; Comparar los 4 digitos de la alarma con los contadores actuales.
    ; cp hace la resta y actualiza banderas, pero no guarda el resultado.
    ; brne salta si la resta no dio cero (los valores son distintos).
    ; Si cualquier digito no coincide, se salta INC_MIN sin activar.
    lds r26, 0x010E          ; alarm_min_u
    cp r26, counter_min_u
    brne INC_MIN
    lds r26, 0x010F          ; alarm_min_d
    cp r26, counter_min_d
    brne INC_MIN
    lds r26, 0x010C          ; alarm_hr_u
    cp r26, counter_hr_u
    brne INC_MIN
    lds r26, 0x010D          ; alarm_hr_d
    cp r26, counter_hr_d
    brne INC_MIN

    ; Si llegamos aqui, los 4 digitos coincidieron -> activar alarma
    ldi r26, 1
    sts 0x010B, r26          ; alarm_active = 1

    ; Cascada de incremento: minutos -> horas
    ; Cada nivel solo se ejecuta si el nivel anterior desbordó.
    ; Si no desbordó, se sale con rjmp END_T0.
INC_MIN:
    ; Incrementar unidades de minutos (0-9)
    inc counter_min_u
    ldi temp, 10
    cp counter_min_u, temp
    brsh SKIP_T3             ; si llegó a 10, desborde de unidades
    rjmp END_T0
SKIP_T3:
    clr counter_min_u        ; reiniciar unidades
    ; Incrementar decenas de minutos (0-5)
    inc counter_min_d
    ldi temp, 6
    cp counter_min_d, temp
    brsh SKIP_T4             ; si llegó a 6, completó 60 minutos
    rjmp END_T0
SKIP_T4:
    clr counter_min_d        ; reiniciar decenas de minutos
    ; Incrementar unidades de horas
    inc counter_hr_u
    ; Hay dos casos para el maximo de horas:
    ;   Si decena < 2 (horas 00-19): unidades pueden llegar hasta 9
    ;   Si decena = 2 (horas 20-23): unidades solo pueden llegar hasta 3
    ;   (la siguiente seria 24 que no existe)
    ldi temp, 2
    cp counter_hr_d, temp
    brlo CHK_HRU9            ; si decena < 2, verificar si unidad llego a 10
    ; decena = 2: verificar si unidad llego a 4 (hora 24)
    ldi temp, 4
    cp counter_hr_u, temp
    brsh SKIP_T5             ; si unidad >= 4, resetear todo a 00:00
    rjmp END_T0
SKIP_T5:
    clr counter_hr_u         ; reiniciar -> medianoche 00:00
    clr counter_hr_d
    rjmp END_T0
CHK_HRU9:
    ; decena < 2: verificar si unidad llego a 10
    ldi temp, 10
    cp counter_hr_u, temp
    brsh SKIP_T6
    rjmp END_T0
SKIP_T6:
    clr counter_hr_u         ; reiniciar unidades y avanzar decena
    inc counter_hr_d

END_T0:
    pop r26
    pop temp
    out SREG, temp
    pop temp
    reti

; ISR PCINT0 - Boton D8 (PB0)
; Tiene prioridad condicional:
;   Si alarm_active=1 -> apagar la alarma
;   Si no             -> toggle config_mode (entrar/salir de configuracion)
; Solo actua en flancos negativos (boton presionado, no al soltar).
ISR_PCINT0:
    push temp
    in temp, SREG
    push temp
    push r27
    push r26

    in r27, PINB             ; leer estado actual de PINB

    ; Detectar flanco negativo en PB0:
    ; Condicion 1: el estado anterior de PB0 debe ser 1 (estaba suelto)
    ; Condicion 2: el estado actual de PB0 debe ser 0 (ahora esta presionado)
    ; Si cualquiera falla, no fue un flanco negativo -> ignorar
    lds r26, 0x0101          ; leer last_pinb
    andi r26, 0b00000001     ; aislar solo el bit 0 (PB0)
    breq PCINT0_END          ; si antes era 0, no es flanco negativo -> salir
    sbrc r27, 0              ; si ahora es 1 (suelto), no es flanco negativo
    rjmp PCINT0_END

    ; Verificar antirebote: si el contador no es cero, ignorar la pulsacion
    lds r26, 0x0108
    tst r26
    brne PCINT0_END
    ldi r26, 3               ; cargar ~50ms de antirebote (3 overflows * 16.4ms)
    sts 0x0108, r26

    ; Prioridad: si la alarma esta sonando, apagarla 
    lds r26, 0x010B          ; leer alarm_active
    tst r26
    breq PCINT0_CFG          ; si no suena, ir a logica de configuracion

    ; Apagar todo lo relacionado con la alarma de inmediato
    ldi r26, 0
    sts 0x010B, r26          ; alarm_active = 0 (dejar de sonar)
    sts 0x0100, r26          ; config_mode  = 0 (por si acaso)
    sts 0x0102, r26          ; blink_count  = 0 (para que el parpadeo empiece limpio)
    cbi PORTB, 2             ; apagar buzzer directamente sin esperar al proximo overflow
    ;la alarma seguira configurada
    ; para volver a sonar al dia siguiente a la misma hora
    rjmp PCINT0_END

    ; Toggle de config_mode
    ; Si ya estabamos configurando: salir
    ; Si estabamos en modo normal:  entrar
PCINT0_CFG:
    lds r26, 0x0100          ; leer config_mode
    tst r26
    breq PCINT0_ENTER        ; si es 0, entrar a config

    ; Salir de config_mode
    ldi temp, 0
    sts 0x0100, temp         ; config_mode = 0
    sts 0x0102, temp         ; blink_count = 0
    ; Reiniciar el segundo parcial para que el reloj no se adelante
    ; por el tiempo que estuvo pausado durante la configuracion
    clr counter_sec
    clr timer_count
    ; Si el modo activo era el de alarma, marcarla como habilitada
    lds r26, 0x0103          ; leer view_mode
    cpi r26, 2               ; era modo alarma?
    brne PCINT0_END
    ldi r26, 1
    sts 0x0110, r26          ; alarm_enabled = 1
    rjmp PCINT0_END

PCINT0_ENTER:
    ; Entrar a config_mode
    ldi temp, 1
    sts 0x0100, temp         ; config_mode = 1
    ldi temp, 0
    sts 0x0102, temp         ; blink_count = 0 (para que el LED encienda limpio)

PCINT0_END:
    ; SIEMPRE actualizar last_pinb al estado actual
    in r27, PINB
    sts 0x0101, r27
    pop r26
    pop r27
    pop temp
    out SREG, temp
    pop temp
    reti

; ISR PCINT1 - Botones A0 (PC0) y A1 (PC1)
;
; Solo actua cuando config_mode=1.
; Segun view_mode:
;   view_mode=0 -> CFG_HORA   (A1=horas, A0=minutos)
;   view_mode=1 -> CFG_FECHA  (A1=dias, A0=mes)
;   view_mode=2 -> CFG_ALARMA (A1=horas alarma, A0=minutos alarma)
;
; Todas las secciones usan el mismo mecanismo de flanco negativo:
; comparan el estado anterior (last_pinc) con el actual (r27)
; para actuar solo al presionar, no al soltar.
ISR_PCINT1:
    push temp
    in temp, SREG
    push temp
    push r27
    push r26

    in r27, PINC             ; leer estado actual de PINC

    ; Ignorar si no estamos en config_mode
    lds r26, 0x0100
    tst r26
    brne SKIP_001
    rjmp P1_EXIT             ; config_mode=0 -> salir sin hacer nada
SKIP_001:
    ; Despachar segun view_mode
    lds r26, 0x0103
    cpi r26, 0
    breq CFG_HORA
    cpi r26, 1
    breq CFG_FECHA
    rjmp CFG_ALARMA


;  Config hora: A1 incrementa horas, A0 incrementa minutos 
CFG_HORA:
    ; Detectar flanco negativo en PC1 (A1 = boton de horas)
    mov r26, last_pinc
    andi r26, 0b00000010     ; aislar bit 1 (PC1)
    breq CFG_HORA_MIN        ; si antes era 0, no es flanco -> ir a minutos
    sbrc r27, 1              ; si ahora es 1 (suelto), no es flanco
    rjmp CFG_HORA_MIN

    ; Incrementar horas (formato 24h, maximo 23)
    inc counter_hr_u         ; incrementar unidades
    ldi temp, 10
    cp counter_hr_u, temp
    brlo CHK_HR_MAX          ; si unidades < 10, solo verificar maximo
    clr counter_hr_u         ; unidades llegaron a 10 -> resetear y subir decena
    inc counter_hr_d

CHK_HR_MAX:
    ; Verificar si se llego a hora 24 (invalida):
    ; Si decena = 2 y unidades = 4 -> resetear a 00
    ldi temp, 2
    cp counter_hr_d, temp
    breq SKIP_002            ; si decena = 2, verificar unidades tambien
    rjmp P1_DONE             ; si decena < 2, todo bien
SKIP_002:
    ldi temp, 4
    cp counter_hr_u, temp
    breq SKIP_003            ; si unidades = 4, resetear
    rjmp P1_DONE
SKIP_003:
    clr counter_hr_u         ; resetear hora a 00:xx
    clr counter_hr_d
    rjmp P1_DONE

CFG_HORA_MIN:
    ; Detectar flanco negativo en PC0 (A0 = boton de minutos)
    mov r26, last_pinc
    andi r26, 0b00000001     ; aislar bit 0 (PC0)
    brne SKIP_004            ; si antes era 1, hay posible flanco -> verificar
    rjmp P1_DONE
SKIP_004:
    sbrc r27, 0              ; si ahora es 1 (suelto), no es flanco
    rjmp P1_DONE

    ; Incrementar minutos (maximo 59)
    inc counter_min_u
    ldi temp, 10
    cp counter_min_u, temp
    brlo CHK_MIN_MAX
    clr counter_min_u
    inc counter_min_d

CHK_MIN_MAX:
    ldi temp, 6
    cp counter_min_d, temp
    breq SKIP_005            ; si decenas = 6, resetear minutos a 00
    rjmp P1_DONE
SKIP_005:
    clr counter_min_u
    clr counter_min_d
    rjmp P1_DONE


; Config fecha: A1 incrementa dias, A0 incrementa mes 
CFG_FECHA:
    ; Detectar flanco negativo en PC1 (A1 = boton de dias)
    mov r26, last_pinc
    andi r26, 0b00000010
    breq CFG_FECHA_MES
    sbrc r27, 1
    rjmp CFG_FECHA_MES

    ; Incrementar day_u (unidades del dia)
    lds r26, 0x0104
    inc r26
    ldi temp, 10
    cp r26, temp
    brlo SAVE_DAY            ; si unidades < 10, guardar directamente

    ; Unidades llegaron a 10: resetear unidades y subir decena
    ldi r26, 0
    sts 0x0104, r26
    lds r26, 0x0105
    inc r26
    sts 0x0105, r26
    ; Reconstruir el dia completo para validarlo: day_d*10 + 0
    ; (unidades son 0 despues del desborde)
    lds r26, 0x0105
    ldi temp, 10
    mul r26, temp            ; mul guarda resultado en r1:r0
    mov r26, r0              ; tomar solo la parte baja (day_d*10)
    rjmp CHK_DAY

SAVE_DAY:
    ; Unidades < 10: guardar y reconstruir dia completo = day_d*10 + day_u
    sts 0x0104, r26
    lds temp, 0x0105
    ldi r26, 10
    mul temp, r26            ; day_d * 10
    lds r26, 0x0104
    add r26, r0              ; + day_u = dia completo en r26

CHK_DAY:
    ; Verificar que el dia no exceda el maximo del mes actual.
    ; Se reconstruye el mes como numero para indexar la tabla max_days.
    lds temp, 0x0107         ; month_d
    push r26                 ; guardar dia en la pila (necesitamos r26 para calcular mes)
    ldi r26, 10
    mul temp, r26            ; month_d * 10
    lds r26, 0x0106          ; month_u
    add r26, r0              ; mes completo = month_d*10 + month_u

    ; Usar el mes como indice en la tabla max_days
    ldi ZH, HIGH(max_days<<1)
    ldi ZL, LOW(max_days<<1)
    add ZL, r26              ; Z apunta a max_days[mes]
    ldi temp, 0
    adc ZH, temp
    lpm temp, Z              ; temp = maximo de dias del mes actual

    pop r26                  ; recuperar el dia nuevo de la pila
    ; Si max_days[mes] < dia_nuevo -> overflow de dia
    cp temp, r26             ; compara: temp - r26
    brlo DAY_OVF             ; brlo: salta si temp < r26 (sin signo)
    rjmp P1_DONE

DAY_OVF:
    ; El dia excede el maximo del mes -> resetear a dia 01
    ldi temp, 1
    sts 0x0104, temp         ; day_u = 1
    ldi temp, 0
    sts 0x0105, temp         ; day_d = 0
    rjmp P1_DONE

CFG_FECHA_MES:
    ; Detectar flanco negativo en PC0 (A0 = boton de mes)
    mov r26, last_pinc
    andi r26, 0b00000001
    brne SKIP_006
    rjmp P1_DONE
SKIP_006:
    sbrc r27, 0
    rjmp P1_DONE

    ; Incrementar month_u (unidades del mes)
    lds r26, 0x0106
    inc r26
    ldi temp, 10
    cp r26, temp
    brlo SAVE_MON

    ; Unidades llegaron a 10: resetear y subir decena
    ldi r26, 0
    sts 0x0106, r26
    lds r26, 0x0107
    inc r26
    sts 0x0107, r26
    rjmp CHK_MON

SAVE_MON:
    sts 0x0106, r26          ; guardar unidades de mes

CHK_MON:
    ; Verificar si el mes supero 12 (diciembre).
    lds r26, 0x0107          ; month_d
    cpi r26, 1
    breq SKIP_007            ; si decena = 1, verificar unidades
    rjmp P1_DONE             ; si decena < 1, el mes esta entre 1 y 9, todo bien
SKIP_007:
    lds r26, 0x0106          ; month_u
    cpi r26, 3
    brsh SKIP_008            ; si unidades >= 3, seria mes 13 -> overflow
    rjmp P1_DONE
SKIP_008:
    ; Mes > 12: resetear a enero (mes 01)
    ldi temp, 1
    sts 0x0106, temp         ; month_u = 1
    ldi temp, 0
    sts 0x0107, temp         ; month_d = 0

    ; Verificar que el dia actual sea valido en enero.
    lds r26, 0x0104          ; day_u
    lds temp, 0x0105         ; day_d
    push r26
    ldi r26, 10
    mul temp, r26            ; day_d * 10
    pop r26
    add r26, r0              ; dia completo = day_d*10 + day_u
    cpi r26, 29
    brsh SKIP_009            ; si dia >= 29, ajustar a 28
    rjmp P1_DONE
SKIP_009:
    ldi temp, 8
    sts 0x0104, temp         ; day_u = 8 -> dia = 28
    ldi temp, 2
    sts 0x0105, temp         ; day_d = 2
    rjmp P1_DONE


; Config alarma: A1 incrementa horas, A0 incrementa minutos 
CFG_ALARMA:
    ; Detectar flanco negativo en PC1 (A1 = boton de horas de alarma)
    mov r26, last_pinc
    andi r26, 0b00000010
    breq CFG_ALM_MIN
    sbrc r27, 1
    rjmp CFG_ALM_MIN

    ; Incrementar alarm_hr_u
    lds temp, 0x010C         ; alarm_hr_u
    inc temp
    cpi temp, 10
    brlo SAVE_AHU            ; si unidades < 10, guardar
    ldi temp, 0
    sts 0x010C, temp         ; resetear unidades y subir decena
    lds temp, 0x010D         ; alarm_hr_d
    inc temp
    sts 0x010D, temp

SAVE_AHU:
    sts 0x010C, temp         ; guardar unidades de hora de alarma

    ; Verificar maximo 23 (igual que en config hora)
    lds temp, 0x010D         ; alarm_hr_d
    cpi temp, 2
    brne ALM_HR_OK           ; si decena != 2, todo bien
    lds temp, 0x010C         ; alarm_hr_u
    cpi temp, 4
    brlo ALM_HR_OK           ; si unidades < 4, todo bien (horas 20-23)
    ; Seria hora 24 -> resetear a 00:xx
    ldi temp, 0
    sts 0x010C, temp         ; alarm_hr_u = 0
    sts 0x010D, temp         ; alarm_hr_d = 0
ALM_HR_OK:
    rjmp P1_DONE

CFG_ALM_MIN:
    ; Detectar flanco negativo en PC0 (A0 = boton de minutos de alarma)
    mov r26, last_pinc
    andi r26, 0b00000001
    brne SKIP_012
    rjmp P1_DONE
SKIP_012:
    sbrc r27, 0
    rjmp P1_DONE

    ; Incrementar alarm_min_u
    lds temp, 0x010E         ; alarm_min_u
    inc temp
    cpi temp, 10
    brlo SAVE_AMU
    ldi temp, 0
    sts 0x010E, temp         ; resetear unidades y subir decena
    lds temp, 0x010F         ; alarm_min_d
    inc temp
    sts 0x010F, temp
    cpi temp, 6
    breq SKIP_013            ; si decenas = 6, resetear minutos a 00
    rjmp P1_DONE
SKIP_013:
    ldi temp, 0
    sts 0x010E, temp         ; alarm_min_u = 0
    sts 0x010F, temp         ; alarm_min_d = 0
    rjmp P1_DONE

SAVE_AMU:
    sts 0x010E, temp         ; guardar unidades de minutos de alarma

P1_DONE:
    mov last_pinc, r27
    rjmp P1_RETURN

P1_EXIT:
    ; Salida cuando config_mode era 0: tambien actualizar last_pinc
    mov last_pinc, r27

P1_RETURN:
    pop r26
    pop r27
    pop temp
    out SREG, temp
    pop temp
    reti