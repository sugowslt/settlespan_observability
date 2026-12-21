# Observability Lab

Spring Actuator·Prometheus·Grafana로 요청을 추적하고, 경보가 언제 울리고 언제 해제되는지 확인한 로컬 관측 실습입니다.

[로컬 실행](#실행-방법) · [테스트](#테스트) · [프로젝트 둘러보기](viewer.html)

| 보고 싶은 것 | 확인하는 곳 |
| --- | --- |
| 실패한 요청의 경로 | `X-Trace-Id`와 구조화 로그 |
| 응답 지연과 오류 추이 | Prometheus 지표와 Grafana 대시보드 |
| 경보가 평상시에도 울리는지 | 드릴과 정상 요청을 `traffic_type`으로 분리해 비교 |

> 일반 요청과 실험 요청을 구분합니다. 경보는 일반 요청의 지연과 오류율을 기준으로 울립니다. 실험에서는 지연이나 오류를 발생시킨 뒤 지표가 기준을 넘기까지 걸린 시간(TTD)을 측정합니다.

## 무엇을 해결했나

- `X-Trace-Id` 기반 요청 추적
- 구조화 로그 + 표준 에러 응답
- Prometheus 수집 + Grafana 대시보드 자동 프로비저닝
- alert rule 설정 및 반복 드릴
- `X-Traffic-Type` 기반 `traffic_type` 라벨 분리
- [기존 정상 요청 실험](normal-traffic-false-positive-report.md): 180초 동안 30회 확인한 결과 지연·오류율 경보 0건

잘못된 JSON을 서버 오류로 처리하면 5xx 비율이 실제보다 높아집니다. 요청 본문이 비었거나 형식이 잘못되면 `400`을 반환하고, 서버 내부 오류는 `500`으로 구분합니다. 테스트에서 HTTP 응답과 Prometheus 요청 건수를 함께 확인합니다.

`Project3AppDown`은 수집에 실패하거나 수집 대상 전체가 1분 동안 보이지 않으면 울립니다. 이 경보만으로 앱이 종료됐다고 단정할 수는 없습니다.

## 기술 스택

- Kotlin + Spring Boot
- Spring Actuator, Micrometer
- Prometheus, Grafana
- Docker Compose
- GitHub Actions(CI)

## 실행 방법

### 앱 실행

```bash
cd app
./gradlew bootRun
```

확인:
- Health: `http://localhost:8080/actuator/health`
- Metrics: `http://localhost:8080/actuator/prometheus`

### 관측 스택 실행

```bash
docker compose up -d
```

확인:
- Prometheus: `http://localhost:19090`
- Grafana: `http://localhost:13000` (`admin/admin`)

Grafana에는 Prometheus 데이터소스와 `Backend Observability` 대시보드가 자동으로 등록됩니다.

### 테스트

```bash
cd app
./gradlew test
```

아래 명령은 저장소 루트에서 실행합니다. 앱에 부하를 주거나 실행 중인 경보 설정을 바꾸지 않습니다.

```powershell
pwsh -File scripts/test-drill-observations.ps1
pwsh -File scripts/test-drill-worker-lifecycle.ps1
cd prometheus
promtool test rules alerts.test.yml
```

반복 실험은 Prometheus가 최근 45초 이내에 앱 지표를 수집했고, 이전 실험의 지연·오류율이 기준을 넘지 않을 때만 시작합니다. 기준선을 확인하지 못한 회차는 건너뜁니다. 정해진 시간 안에 기준을 넘지 않으면 `-1`, 지표 조회에 실패하거나 부하를 생성한 워커가 제한 시간 내에 끝나지 않으면 `null`을 기록합니다. 둘 다 중앙값에서 제외하고 유효한 측정값이 지표별로 3건 미만이면 중앙값을 `null`로 남깁니다. 한 회차라도 끝나지 않으면 결과에 `complete: false`를 기록하고 실패로 종료합니다.

## clone만 해도 바로 보기

루트에 `viewer.html`을 넣어뒀어요. clone만 해도 브라우저로 바로 열 수 있습니다.

```bash
git clone git@github.com:sugowslt/kotlin-backend-observability-lab.git
open kotlin-backend-observability-lab/viewer.html
```

## 트러블슈팅

- Prometheus rules 미노출: compose 볼륨 마운트가 누락되어서 추가했어요.
- histogram 미노출로 p95 query 실패: `http.server.requests` 히스토그램을 활성화하고 `histogram_quantile` 기반 p95로 변경했습니다.
- 반복 드릴에서 TTD 0초 왜곡: 이전 run 윈도우 잔존 문제로, cooldown + baseline recovery 체크를 추가했어요.
- drill 트래픽이 운영 경보 오염: `X-Traffic-Type`, `traffic_type` 라벨을 도입해서 해결했습니다.
