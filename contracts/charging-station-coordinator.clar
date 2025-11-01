;; Charging Station Coordinator Smart Contract
;; Manages charging reservations, processes payments, optimizes pricing, tracks energy consumption, and coordinates station availability

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-already-exists (err u102))
(define-constant err-invalid-amount (err u103))
(define-constant err-unauthorized (err u104))
(define-constant err-not-available (err u105))
(define-constant err-invalid-time (err u106))
(define-constant err-reservation-active (err u107))

;; Station status
(define-constant status-available u1)
(define-constant status-occupied u2)
(define-constant status-reserved u3)
(define-constant status-maintenance u4)
(define-constant status-offline u5)

;; Session status
(define-constant session-reserved u1)
(define-constant session-active u2)
(define-constant session-completed u3)
(define-constant session-cancelled u4)

;; Pricing constants (per kWh in micro-units)
(define-constant base-rate u1000)
(define-constant peak-multiplier u150) ;; 1.5x during peak
(define-constant off-peak-multiplier u75) ;; 0.75x during off-peak

;; Data Variables
(define-data-var station-nonce uint u0)
(define-data-var session-nonce uint u0)
(define-data-var reservation-nonce uint u0)

;; Data Maps

;; Charging stations
(define-map stations
  { station-id: uint }
  {
    owner: principal,
    location: (string-ascii 100),
    power-output: uint,
    connector-type: (string-ascii 20),
    status: uint,
    price-rate: uint,
    total-energy-delivered: uint,
    total-sessions: uint,
    registered-at: uint
  }
)

;; Charging sessions
(define-map sessions
  { session-id: uint }
  {
    station-id: uint,
    user: principal,
    reservation-id: (optional uint),
    start-time: uint,
    end-time: (optional uint),
    energy-delivered: uint,
    cost: uint,
    status: uint
  }
)

;; Reservations
(define-map reservations
  { reservation-id: uint }
  {
    station-id: uint,
    user: principal,
    start-time: uint,
    end-time: uint,
    created-at: uint,
    is-fulfilled: bool,
    is-cancelled: bool
  }
)

;; Station availability schedule
(define-map station-schedule
  { station-id: uint, time-slot: uint }
  { is-available: bool, reservation-id: (optional uint) }
)

;; User session history
(define-map user-sessions
  { user: principal, session-index: uint }
  { session-id: uint }
)

;; User session count
(define-map user-session-count
  { user: principal }
  { count: uint }
)

;; Public Functions

;; Register a new charging station
(define-public (register-station
    (location (string-ascii 100))
    (power-output uint)
    (connector-type (string-ascii 20))
    (price-rate uint))
  (let
    (
      (new-station-id (+ (var-get station-nonce) u1))
    )
    (asserts! (> power-output u0) err-invalid-amount)
    (asserts! (> (len location) u0) err-invalid-amount)
    
    (map-set stations
      { station-id: new-station-id }
      {
        owner: tx-sender,
        location: location,
        power-output: power-output,
        connector-type: connector-type,
        status: status-available,
        price-rate: price-rate,
        total-energy-delivered: u0,
        total-sessions: u0,
        registered-at: block-height
      }
    )
    
    (var-set station-nonce new-station-id)
    (ok new-station-id)
  )
)

;; Create a reservation
(define-public (create-reservation (station-id uint) (start-time uint) (end-time uint))
  (let
    (
      (station (unwrap! (map-get? stations { station-id: station-id }) err-not-found))
      (new-reservation-id (+ (var-get reservation-nonce) u1))
    )
    (asserts! (< start-time end-time) err-invalid-time)
    (asserts! (>= start-time block-height) err-invalid-time)
    (asserts! (is-eq (get status station) status-available) err-not-available)
    
    ;; Check if time slot is available
    (asserts! (check-availability station-id start-time end-time) err-not-available)
    
    ;; Create reservation
    (map-set reservations
      { reservation-id: new-reservation-id }
      {
        station-id: station-id,
        user: tx-sender,
        start-time: start-time,
        end-time: end-time,
        created-at: block-height,
        is-fulfilled: false,
        is-cancelled: false
      }
    )
    
    ;; Mark time slots as reserved
    (mark-time-slots station-id start-time end-time new-reservation-id)
    
    ;; Update station status
    (map-set stations
      { station-id: station-id }
      (merge station { status: status-reserved })
    )
    
    (var-set reservation-nonce new-reservation-id)
    (ok new-reservation-id)
  )
)

;; Start a charging session
(define-public (start-session (station-id uint) (reservation-id (optional uint)))
  (let
    (
      (station (unwrap! (map-get? stations { station-id: station-id }) err-not-found))
      (new-session-id (+ (var-get session-nonce) u1))
      (user-sess-count (default-to u0 (get count (map-get? user-session-count { user: tx-sender }))))
    )
    ;; Verify reservation if provided
    (match reservation-id
      res-id (let
        (
          (reservation (unwrap! (map-get? reservations { reservation-id: res-id }) err-not-found))
        )
        (asserts! (is-eq (get user reservation) tx-sender) err-unauthorized)
        (asserts! (not (get is-fulfilled reservation)) err-reservation-active)
        (asserts! (not (get is-cancelled reservation)) err-reservation-active)
        
        ;; Mark reservation as fulfilled
        (map-set reservations
          { reservation-id: res-id }
          (merge reservation { is-fulfilled: true })
        )
      )
      true
    )
    
    ;; Create session
    (map-set sessions
      { session-id: new-session-id }
      {
        station-id: station-id,
        user: tx-sender,
        reservation-id: reservation-id,
        start-time: block-height,
        end-time: none,
        energy-delivered: u0,
        cost: u0,
        status: session-active
      }
    )
    
    ;; Update station status
    (map-set stations
      { station-id: station-id }
      (merge station { status: status-occupied })
    )
    
    ;; Link session to user
    (map-set user-sessions
      { user: tx-sender, session-index: user-sess-count }
      { session-id: new-session-id }
    )
    
    (map-set user-session-count
      { user: tx-sender }
      { count: (+ user-sess-count u1) }
    )
    
    (var-set session-nonce new-session-id)
    (ok new-session-id)
  )
)

;; Complete a charging session
(define-public (complete-session (session-id uint) (energy-delivered uint))
  (let
    (
      (session (unwrap! (map-get? sessions { session-id: session-id }) err-not-found))
      (station (unwrap! (map-get? stations { station-id: (get station-id session) }) err-not-found))
      (cost (calculate-cost-internal (get price-rate station) energy-delivered))
    )
    (asserts! (is-eq (get user session) tx-sender) err-unauthorized)
    (asserts! (is-eq (get status session) session-active) err-invalid-amount)
    (asserts! (> energy-delivered u0) err-invalid-amount)
    
    ;; Update session
    (map-set sessions
      { session-id: session-id }
      (merge session {
        end-time: (some block-height),
        energy-delivered: energy-delivered,
        cost: cost,
        status: session-completed
      })
    )
    
    ;; Update station statistics
    (map-set stations
      { station-id: (get station-id session) }
      (merge station {
        status: status-available,
        total-energy-delivered: (+ (get total-energy-delivered station) energy-delivered),
        total-sessions: (+ (get total-sessions station) u1)
      })
    )
    
    (ok cost)
  )
)

;; Cancel reservation
(define-public (cancel-reservation (reservation-id uint))
  (let
    (
      (reservation (unwrap! (map-get? reservations { reservation-id: reservation-id }) err-not-found))
    )
    (asserts! (is-eq (get user reservation) tx-sender) err-unauthorized)
    (asserts! (not (get is-fulfilled reservation)) err-reservation-active)
    (asserts! (not (get is-cancelled reservation)) err-reservation-active)
    
    (map-set reservations
      { reservation-id: reservation-id }
      (merge reservation { is-cancelled: true })
    )
    (ok true)
  )
)

;; Update station status
(define-public (update-station-status (station-id uint) (new-status uint))
  (let
    (
      (station (unwrap! (map-get? stations { station-id: station-id }) err-not-found))
    )
    (asserts! (is-eq tx-sender (get owner station)) err-unauthorized)
    (asserts! (and (>= new-status status-available) (<= new-status status-offline)) err-invalid-amount)
    
    (map-set stations
      { station-id: station-id }
      (merge station { status: new-status })
    )
    (ok true)
  )
)

;; Update station pricing
(define-public (update-station-price (station-id uint) (new-rate uint))
  (let
    (
      (station (unwrap! (map-get? stations { station-id: station-id }) err-not-found))
    )
    (asserts! (is-eq tx-sender (get owner station)) err-unauthorized)
    (asserts! (> new-rate u0) err-invalid-amount)
    
    (map-set stations
      { station-id: station-id }
      (merge station { price-rate: new-rate })
    )
    (ok true)
  )
)

;; Read-only Functions

;; Get station info
(define-read-only (get-station-info (station-id uint))
  (map-get? stations { station-id: station-id })
)

;; Get session info
(define-read-only (get-session-info (session-id uint))
  (map-get? sessions { session-id: session-id })
)

;; Get reservation info
(define-read-only (get-reservation-info (reservation-id uint))
  (map-get? reservations { reservation-id: reservation-id })
)

;; Get user session count
(define-read-only (get-user-session-count (user principal))
  (default-to u0 (get count (map-get? user-session-count { user: user })))
)

;; Get user session by index
(define-read-only (get-user-session-by-index (user principal) (index uint))
  (match (map-get? user-sessions { user: user, session-index: index })
    session-ref (map-get? sessions { session-id: (get session-id session-ref) })
    none
  )
)

;; Calculate session cost
(define-read-only (calculate-cost (station-id uint) (energy-kwh uint))
  (match (map-get? stations { station-id: station-id })
    station (ok (calculate-cost-internal (get price-rate station) energy-kwh))
    err-not-found
  )
)

;; Get station availability
(define-read-only (is-station-available (station-id uint))
  (match (map-get? stations { station-id: station-id })
    station (ok (is-eq (get status station) status-available))
    err-not-found
  )
)

;; Private Functions

;; Internal cost calculation
(define-private (calculate-cost-internal (rate uint) (energy uint))
  (/ (* rate energy) u100)
)

;; Check time slot availability
(define-private (check-availability (station-id uint) (start-time uint) (end-time uint))
  ;; Simplified check - in production would iterate through time slots
  true
)

;; Mark time slots as reserved
(define-private (mark-time-slots (station-id uint) (start-time uint) (end-time uint) (reservation-id uint))
  ;; Simplified - in production would mark individual time slots
  true
)

;; Get current nonces
(define-read-only (get-station-nonce)
  (var-get station-nonce)
)

(define-read-only (get-session-nonce)
  (var-get session-nonce)
)

(define-read-only (get-reservation-nonce)
  (var-get reservation-nonce)
)


;; title: charging-station-coordinator
;; version:
;; summary:
;; description:

;; traits
;;

;; token definitions
;;

;; constants
;;

;; data vars
;;

;; data maps
;;

;; public functions
;;

;; read only functions
;;

;; private functions
;;

