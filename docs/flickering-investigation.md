# 3DGS Rendering Flickering/Shaking Investigation

## Problem

Apple Vision Pro에서 1.15M+ Gaussian splats를 렌더링할 때, 머리를 움직이면 3D 모델이 흔들리거나 잠시 사라졌다가 다시 나타나는 현상 발생.

- splat 수가 많을수록 심함 (1.15M → 눈에 띔, 1.4M → 심각)
- UI 윈도우까지 함께 흔들리는 경우도 있음
- 화면 녹화에는 흔들림이 안 잡힘 (`highQualityDepth = false` 기준)

---

## Root Cause Analysis

### Vision Pro 렌더링 파이프라인 이해

Vision Pro는 매 프레임 다음 과정을 거친다:

```
앱 렌더링 (GPU)  →  Compositor  →  Reprojection  →  디스플레이
   ↓                                    ↓
 색상 + depth 버퍼 생성          머리 움직임에 맞춰
                                이전 프레임을 보정하여 표시
```

1. **앱이 프레임을 렌더링**: vertex shader가 각 splat의 위치·색상·크기를 계산하고, fragment shader가 블렌딩하여 색상 + depth 버퍼를 생성
2. **Compositor**: 여러 앱/윈도우의 렌더 결과를 합성
3. **Reprojection**: 렌더링 시점과 실제 표시 시점 사이의 머리 움직임을 depth 버퍼 기반으로 보정

### GPU가 하는 일 (매 프레임)

1.15M splats 기준으로 매 프레임:

| 단계 | 작업 | 비용 |
|------|------|------|
| **Depth Sort** | 1.15M splats를 카메라 거리순 정렬 (back-to-front) | CPU: 70~105ms |
| **Vertex Shader** | 각 splat의 3D 위치 → 2D 화면 좌표 변환, covariance 계산 | GPU |
| **Fragment Shader** | 각 splat의 alpha 블렌딩 렌더링 | GPU |
| **Depth Buffer** | reprojection용 depth 값 기록 | GPU |
| **× 2 (Stereo)** | 양안 렌더링이므로 위 과정 2회 | GPU |

### 프레임 예산

- Vision Pro VSYNC: **90fps → 프레임 예산 11.11ms**
- 실측 GPU command buffer 시간: **55~91ms** (때때로 100ms+)
- **프레임 예산을 5~9배 초과**

### 왜 흔들리는가

```
정상 상태 (11ms 이내):
  렌더링 → depth 정확 → reprojection 정확 → 부드러운 화면

현재 상태 (55~91ms):
  렌더링 지연 → 오래된 depth로 reprojection → 보정 부정확 → 흔들림
                                              └→ GPU 과점유로 시스템 전체 영향 → 윈도우도 흔들림
```

**핵심**: GPU가 3DGS 렌더링에 과도한 시간을 소모하여:
1. **reprojection 품질 저하**: 오래된/부정확한 depth 버퍼로 머리 움직임 보정이 부정확
2. **시스템 전체 영향**: GPU를 3DGS가 과점유하여 Vision Pro의 시스템 렌더링(윈도우, compositor)에도 영향

### 화면 녹화로 구분하는 진단법

화면 녹화는 **렌더링된 프레임**을 캡처하지, **reprojection 후 결과**는 캡처하지 않는다. 이를 이용해 문제 레벨을 구분 가능:

| 화면 녹화 결과 | 의미 | 상태 |
|---------------|------|------|
| 떨림 안 잡힘 | 렌더 프레임은 정상, **reprojection 아티팩트** | GPU가 느리지만 프레임은 생성됨 |
| 떨림 잡힘 | **렌더 프레임 자체가 깨짐** | GPU 임계점 초과, 프레임 생성 실패 |

테스트 결과:
- `highQualityDepth = false`: 녹화에 안 잡힘 → reprojection 문제 (현재 상태)
- `highQualityDepth = true`: 녹화에 잡힘 → GPU 부하 추가로 임계점 초과하여 렌더 자체 실패

---

## Investigation: SampleApp vs SharpMemory

MetalSplatter 라이브러리의 SampleApp과 SharpMemory 앱의 차이를 분석하여 성능 차이 원인을 추적했다.

### 동일한 부분

| 항목 | 비고 |
|------|------|
| SplatSorter.swift | upstream 원본과 100% 동일 |
| SplatRenderer.swift | upstream 원본과 100% 동일 |
| CompositorServices 설정 | depthFormat, colorFormat, foveation, layout 모두 동일 |
| maxSimultaneousRenders | 3 (동일) |
| inFlightSemaphore | 3 (동일) |

### 차이점

#### 1. `highQualityDepth`

| | SampleApp | SharpMemory |
|---|-----------|-------------|
| 값 | `true` (기본값) | `false` (명시적) |

- `true`: GPU 부하 ~5% 증가, depth 버퍼 품질 향상 → reprojection 부드러움
- 프레임 예산 내에서는 `true`가 유리하지만, 이미 초과한 상태에서는 역효과
- **테스트**: `true`로 변경 시 흔들림 악화 (녹화에도 잡힘 → 렌더 자체 실패)

#### 2. `encodePresent` 호출 조건

| | SampleApp | SharpMemory |
|---|-----------|-------------|
| 호출 | 항상 | render 성공 시에만 |

- SampleApp: `render()`가 거의 항상 성공하므로 조건 분기 불필요
- SharpMemory: sort timeout으로 `render()`가 false 반환 가능
- **테스트**: 항상 호출로 변경 시 악화 — depth 없는 빈 프레임이 reprojection을 완전히 깨뜨림

#### 3. Hand Tracking

| | SampleApp | SharpMemory (이전) | SharpMemory (현재) |
|---|-----------|-------------------|-------------------|
| 방식 | 없음 | ARKit HandTrackingProvider | Spatial Events API (`onSpatialEvent`) |
| GPU 오버헤드 | 없음 | **높음** (시스템 ML 파이프라인) | 없음 (compositor 내장) |

- **Attempt #14에서 확인**: HandTrackingProvider를 ARSession에 등록하는 것 자체가 시스템 GPU 리소스를 소모하여 렌더링 불안정의 주요 원인이었음
- **현재**: `LayerRenderer.onSpatialEvent`로 전환하여 HandTrackingProvider 완전 제거

---

## Sort Pipeline Deep Dive

### 정렬 알고리즘

`SplatSorter.swift`의 `performSort()`:

```
Phase 1: Depth 계산 (CPU)
  → 1.15M splats 순회, 각 splat과 카메라 간 거리² 계산

Phase 2: 정렬 (CPU)  
  → Swift stdlib introsort (O(n log n)), ~20M 비교 연산

Phase 3: Index Buffer 기록
  → sorted 순서대로 Metal buffer에 ChunkedSplatIndex 기록

Phase 4: Buffer 유효화
  → 렌더러가 사용할 수 있도록 valid 플래그 설정
```

### Sort Timeout과 프레임 드롭

`SplatRenderer.render()`에서 sort 결과를 기다리는 흐름:

```swift
// 1. 즉시 시도
var splatIndexBuffer = sorter.tryObtainSortedIndices()

// 2. 없으면 sortTimeout까지 대기 (10ms 간격 폴링)
if splatIndexBuffer == nil && sortTimeout > 0 {
    while splatIndexBuffer == nil && Date() < deadline {
        Thread.sleep(forTimeInterval: 0.01)
        splatIndexBuffer = sorter.tryObtainSortedIndices()
    }
}

// 3. 여전히 없으면 프레임 드롭
guard let splatIndexBuffer else { return false }
```

- 기본 `sortTimeout`: 0.1초
- CPU sort: 70~105ms → timeout 내에 완료 못할 수 있음 → `return false` → 프레임 드롭

---

## Attempts and Results

| # | 시도 | 변경 내용 | 결과 | 상태 |
|---|------|----------|------|------|
| 1 | Release 빌드 + 디버거 미연결 | Xcode Stop 후 홈에서 직접 실행 | 주기적 깜빡임 해결 | ✅ 필수 |
| 2 | `highQualityDepth = true` | GPU depth 품질 향상 | 흔들림 악화 (녹화에도 잡힘) | ❌ 되돌림 |
| 3 | `encodePresent` 항상 호출 | SampleApp 방식으로 변경 | 화면 전체 깜빡임 악화 | ❌ 되돌림 |
| 4 | Sort throttling | position/angle threshold + min interval | 작은 움직임 개선, 큰 움직임 여전 | ❌ upstream 복원 |
| 5 | Pre-allocated GPU buffers | index/vertex buffer 사전 할당 | 로딩 시 개선 | ✅ 유지 |
| 6 | World-locked model transform | 초기 device anchor 기준 고정 | 모델 위치 안정화 | ✅ 유지 |
| 7 | `sortTimeout: 0.0` | sort 대기 없이 이전 결과 즉시 사용 | 흔들림 여전 (GPU 렌더 자체가 원인) | ✅ 유지 |
| 8 | Low-opacity splat 필터링 | opacity ≤ 0.01 제거 | ml-sharp 출력에 저 opacity splat 없음 (0 removed) | ❌ 효과 없음, 제거 |
| 9 | `sortTimeout: 0.0` 제거 | SampleApp 기본값(0.1) 복원 | 흔들림 변화 없음 | ✅ upstream 일치 |
| 10 | `renderLoop` paused 복귀 시 `return` 추가 | SampleApp 패턴: `waitUntilRunning()` 후 return으로 루프 재진입 | 프레임 타이밍 재동기화 | ✅ 유지 |
| 11 | TestFlight 배포 테스트 | Archive → TestFlight로 App Store 빌드 파이프라인 적용 | 흔들림 여전 → 빌드 파이프라인이 원인 아님 | ❌ 효과 없음 |
| 12 | SampleApp 패턴 3종 동시 적용 | ① `highQualityDepth=true` ② 빈 프레임 present ③ `encodePresent` 항상 호출 | 흔들림 여전 + 화면 전체 사라짐 현상 | ❌ 되돌림 |
| 13 | Phase 0: #12 되돌림 + highQualityDepth=true 유지 | `splatCount>0` guard 복원, `encodePresent` 조건부 복원, highQualityDepth default(true) 유지 | 흔들림 여전 — 효과 없음 | ❌ 효과 없음 |
| 14 | Phase 0.5: Hand tracking 비활성화 | `updateGestures()` 주석 처리 + ARSession에서 handTracking provider 제거 | **큰 개선**: 화면 전체 사라짐 없음, 모델 떨림은 있으나 훨씬 안정적 | ✅ 원인 확인 |

### Attempt #14 후속: Hand Tracking 대체 방안

Phase 0.5에서 HandTrackingProvider를 완전히 제거하면 큰 개선이 확인되었지만, 제스처 상호작용이 필요. HandTrackingProvider의 GPU 오버헤드 없이 핀치 제스처를 사용할 방법을 조사했다.

#### 시도 A: HandTrackingProvider를 별도 Task로 분리

- **변경**: `updateGestures()`를 렌더 스레드에서 제거하고, `handTracking.anchorUpdates` async sequence로 별도 Task에서 처리
- **결과**: ❌ Phase 0.5보다 다시 흔들림 심해짐, 화면 사라짐 재발
- **원인**: HandTrackingProvider의 GPU 오버헤드는 **어느 스레드에서 읽는지**가 아니라 **ARSession에 등록하는 것 자체**에서 발생. 시스템 레벨 ML 핸드 트래킹 파이프라인이 GPU 리소스를 소모

#### 시도 B: `LayerRenderer.onSpatialEvent` (Spatial Events API)

- **발견**: CompositorServices의 `_CompositorServices_SwiftUI` 프레임워크에 `onSpatialEvent` API 존재
- **원리**: visionOS compositor의 내장 핸드 트래킹을 사용하여 시스템 레벨 핀치 이벤트를 수신. ARKit HandTrackingProvider 없이 동작하므로 추가 GPU 오버헤드 없음
- **구현**:
  - `import _CompositorServices_SwiftUI` + `import SwiftUI` 추가
  - `layerRenderer.onSpatialEvent` 콜백으로 `SpatialEventCollection` 수신
  - `event.inputDevicePose?.pose3D.position`으로 핀치 위치 추출
  - 한 손 핀치 → Y축 회전, 양 손 핀치 → 스케일 (기존과 동일한 제스처 로직)
  - HandTrackingProvider 완전 제거, ARSession은 WorldTrackingProvider만 사용
- **결과**: ✅ 핸드트래킹 동작 확인. 렌더링 안정성은 추가 테스트 필요
- **상태**: 현재 적용 중

| # | 시도 | 변경 내용 | 결과 | 상태 |
|---|------|----------|------|------|
| 15A | Hand tracking → 별도 Task | anchorUpdates async sequence 사용 | 흔들림 재발 — 등록 자체가 GPU 부하 | ❌ 되돌림 |
| 15B | Spatial Events API | `onSpatialEvent`로 시스템 핀치 사용, HandTrackingProvider 완전 제거 | 핸드트래킹 동작, 기존 HandTrackingProvider보다 개선되었으나 Phase 0.5보다 불안정 | 🔄 추가 조사 |
| 15C | onSpatialEvent 격리 테스트 | `setupSpatialEvents()` 호출만 주석 처리 (import 등은 유지) | **Phase 0.5와 동일 안정성** — 화면 사라짐 없음, 모델만 약간 떨림, 윈도우 안정 | ✅ 원인 확인 |

#### 시도 C: onSpatialEvent 격리 테스트 결과 분석

`setupSpatialEvents()` 호출만 주석 처리하고 나머지(import SwiftUI, 메서드 정의 등)는 그대로 유지한 상태에서 테스트.

**결과**: Phase 0.5와 동일한 안정성
- 화면 전체 사라짐: 없음
- 모델 떨림: 머리 움직일 때 약간 (Phase 0.5와 동일 수준)
- 윈도우 흔들림: 없음

**결론**: `layerRenderer.onSpatialEvent` 콜백을 **등록하는 것 자체**가 compositor 레벨에서 추가 처리를 활성화하여 GPU 부하를 발생시킴. HandTrackingProvider보다는 적은 부하이지만, 1.15M splats 렌더링에서 프레임 예산(11ms)이 이미 빠듯한 상황에서 화면 사라짐을 유발할 정도의 영향.

**GPU 오버헤드 비교**:

| 방식 | GPU 오버헤드 | 화면 사라짐 | 모델 떨림 |
|------|------------|-----------|----------|
| HandTrackingProvider (ARKit) | 높음 | 심함 | 심함 |
| onSpatialEvent (Compositor) | 중간 | 가끔 발생 | 중간 |
| 없음 (Phase 0.5) | 없음 | 없음 | 약간 |

### 테스트 환경 (Attempt #12 기준)

- **디바이스**: Apple Vision Pro
- **빌드**: Release 모드, Xcode에서 디버거 미연결 (홈에서 직접 실행)
- **PLY 파일**: 1.15M splats (ml-sharp 출력)
- **MetalSplatter**: upstream 최신 (1.0.1, 커밋 `71ff248`) 과 100% 동일 확인됨
- **SampleApp 비교**: 로컬 빌드 SampleApp도 동일하게 흔들림 발생
- **App Store MetalSplatter (scier 1.2.x)**: 동일 PLY 파일로 부드럽게 렌더링됨

### 주요 교훈

- **`encodePresent` 항상 호출은 위험**: render 실패 시 depth 없는 빈 프레임을 present하면 reprojection이 완전히 깨짐. SampleApp에서 동작하는 이유는 render가 거의 항상 성공하기 때문
- **`highQualityDepth`는 프레임 예산 내에서만 유효**: 이미 예산을 초과한 상태에서 GPU 부하를 추가하면 reprojection 아티팩트에서 렌더 실패로 악화
- **`sortTimeout: 0.0`으로 프레임 드롭은 줄지만 근본 해결 아님**: GPU 렌더링 자체가 11ms를 초과하는 게 진짜 원인
- **SampleApp 패턴 3종 조합도 효과 없음**: `highQualityDepth=true` + 빈 프레임 present + 항상 encodePresent를 동시 적용해도 흔들림 해결 안 됨. 오히려 화면 전체가 사라졌다가 다시 나타나는 증상 발생
- **TestFlight 빌드도 효과 없음**: App Store 빌드 파이프라인(Metal shader pre-compilation, App Thinning 등)은 원인이 아님
- **라이브러리 코드 차이 아님**: SplatSorter, SplatRenderer, shader 모두 upstream과 100% 동일 확인. SampleApp 로컬 빌드도 동일하게 흔들림

### 미해결 의문

- **App Store MetalSplatter 1.2.x는 왜 부드러운가?**: 동일 라이브러리, 동일 PLY, 동일 디바이스인데 App Store 버전만 부드럽게 동작. scier는 "추가 최적화 없다"고 답변. 빌드 파이프라인 차이도 TestFlight 테스트로 배제됨. 근본 원인 불명.
- **iOS 26 SDK 차이?**: scier의 App Store 1.2.x가 iOS 26 SDK로 빌드되었다고 확인. 우리도 동일 SDK 사용 중이므로 이것도 원인 아님.

---

## Solution Strategy

### Phase 1: SampleApp 패턴 매칭 (완료 — 효과 없음)

`sortTimeout`, `highQualityDepth`, `encodePresent`, `renderLoop return` 등 SampleApp과의 코드 차이를 모두 맞춰봤으나 흔들림 해결 안 됨.

### Phase 2: Frustum Culling (완료 — 부분 효과)

CPU sort 단계에서 카메라 시야(frustum) 밖의 splats를 제거하여 sort 및 GPU 렌더링 대상을 줄임.

**구현 위치**: `SplatSorter.swift` — `performSort()` Phase 1에서 VP matrix를 사용한 clip-space 판정

**결과**:
- 부분 시야 (50-60% culled): **90 FPS** — 잘 동작
- 정면 시야 (0% culled): **30 FPS** — frustum culling이 도움 안 됨

**발생한 이슈와 해결**:

1. **frustumCullingReady 데드락**
   - 버그: `doFrustumCull = frustumCullingReady && hasMatrices` → `frustumCullingReady`가 true가 되려면 `doFrustumCull`이 이미 true여야 함 → 영원히 활성화 불가
   - 해결: `doFrustumCull = hasMatrices` (matrices 있으면 항상 시도)

2. **초기 모델 사라짐 (99→100% culled)**
   - 원인: World tracking 초기화 시 VP matrix가 부정확 → 거의 모든 splat이 frustum 밖으로 판정 → 43개만 visible인 상태에서 `frustumCullingReady = true` 설정됨
   - 해결: Warmup 기간 (15회 sort) + 최소 visible 비율 5% 검증
   ```swift
   private var sortCountWithMatrices: Int = 0
   private static let frustumCullingWarmupSorts = 15
   private static let frustumCullingMinVisibleRatio: Float = 0.05
   ```

**한계**: 정면 시야에서 모든 splat이 frustum 안에 있으면 culling 효과 없음 → GPU 렌더링 시간이 병목.

### Phase 3: GPU 렌더링 부하 감소 (완료 — 문제 해결 ✅)

정면 시야에서 1.15M splats → GPU 33ms → 30 FPS 문제를 해결하기 위해 4단계 최적화를 계획하고 순차 테스트.

**핵심 발견**: 30 FPS의 원인은 CPU sort가 아니라 **GPU vertex shader 워크로드**. Sort는 백그라운드 병렬 실행되므로 FPS에 직접 영향 없음.

```
500K splats → GPU ~11ms → 90 FPS ✅
1.15M splats → GPU ~33ms → 30 FPS ❌
```

외부 분석 문서(compass_artifact.md)를 참고하여 최적화 전략을 수립하고, 각 단계를 개별 테스트.

#### Step 1: Dynamic Render Quality = 0.6 — ❌ 효과 없음

visionOS 26의 `layerRenderer.renderQuality` API를 사용하여 fragment 해상도를 60%로 낮춤.

**변경 파일**:
- `SplatConfiguration.swift`: `maxRenderQuality = .init(0.8)` (ceiling)
- `SplatSceneRenderer.swift`: `layerRenderer.renderQuality = .init(0.6)` (runtime)

**결과**: 정면 시야에서 여전히 30 FPS. **원인**: 이 워크로드는 **vertex-bound** (1.15M vertex shader 호출 + SH 평가)이지 fragment-bound가 아님. `renderQuality`는 fragment 해상도만 줄이므로 효과 없음.

**처리**: 코드 유지 (해가 되지 않으므로). 향후 fragment-bound 씬에서 도움 가능.

#### Step 2: SH3 → SH1 다운그레이드 — ✅ 적용

PLY 로드 시 Spherical Harmonics degree를 SH3에서 SH1으로 낮춤.

**변경 파일**:
- `SplatChunk.swift`: `maxSHDegree` 파라미터 추가
  ```swift
  public init(device: MTLDevice, from points: [SplatPoint],
              maxSHDegree: SHDegree = .sh3) throws {
      let detectedDegree = points.first?.color.shDegree ?? .sh0
      let shDegree = min(detectedDegree, maxSHDegree)
      // ...
  }
  ```
- `SplatSceneRenderer.swift`: `maxSHDegree: .sh1` 전달

**효과**:
- GPU vertex shader SH 계산 비용 감소
- SH 계수 메모리 대역폭: 45 Float16/splat → 9 Float16/splat (5x 감소)
- 시각적 영향: 뾰족한 specular 반사만 손실 (대부분 씬에서 invisible)

#### Step 3: Opacity Pruning — ❌ 효과 없음

`opacity < 0.01`인 splats를 로드 시 제거.

**결과**: `1157439 → 1157439 (0 removed)` — 이 PLY 파일에는 저 opacity splat이 존재하지 않음.

**처리**: 코드 제거. 다른 PLY에서는 효과 있을 수 있으나, ml-sharp 출력에서는 해당 없음.

#### Step 4: Distance-based Splat Count Cap — ❌ 시각적 문제

Sort 후 가장 먼 splats를 잘라서 GPU에 전달하는 splat 수를 제한.

**구현**: `SplatSorter.swift` Phase 2.5 (sort 후, buffer write 전)
```swift
let maxGPUSplats = 500_000
let cappedCount = min(visibleSplatCount, maxGPUSplats)
let startOffset = visibleSplatCount - cappedCount  // 가장 먼 splats skip
```

**테스트 결과**:

| Cap | FPS | 시각적 품질 |
|-----|-----|-----------|
| 500K | 90 | ❌ 모델 정면부 완전 사라짐 (57% 절단) |
| 800K | 45 | ❌ 여전히 모델 일부 누락 + FPS도 미달 |

**문제**: 거리 기반 cap은 "절단면"을 만듦. 3DGS에서 splats는 볼륨 전체에 분포하므로, 거리로 자르면 항상 눈에 보이는 단면이 생김. 어떤 cap 값이든 FPS와 시각적 품질 사이에 수용 가능한 균형점이 없음.

**처리**: 코드 제거, 대안 접근법으로 전환.

#### 최종 해결: Scale-based Pruning — ✅ 문제 해결

거리 기반 런타임 cap 대신, **로드 시 가장 작은 splats를 제거**하는 scale-based pruning 적용.

**원리**:
- 각 splat의 볼륨(sx × sy × sz) 계산
- 볼륨 기준으로 정렬하여 가장 작은 splats부터 제거
- 절단면 없이 균일하게 밀도 감소
- 작은 splat = 시각적 기여 최소 (미세한 디테일)

**구현** (`SplatSceneRenderer.swift` `load()`):
```swift
let maxSplatCount = 500_000
if points.count > maxSplatCount {
    var volumes = points.map { point -> Float in
        let s = point.scale.asLinearFloat
        return s.x * s.y * s.z
    }
    volumes.sort()
    let threshold = volumes[points.count - maxSplatCount]
    points.removeAll { point in
        let s = point.scale.asLinearFloat
        return s.x * s.y * s.z < threshold
    }
}
```

**최종 결과**:

| 지표 | 최적화 전 (1.15M) | 최적화 후 (500K) |
|------|-----------------|----------------|
| 정면 FPS | 30 | **90** |
| 부분 시야 FPS | 90 (frustum culling) | 90 |
| 떨림/깜빡임 | 심함 | **없음** |
| Frames Skipped | 다수 | **0** |
| Sort 시간 | 70-100ms | **33-37ms** |
| 시각적 품질 | 원본 | 절단면 없이 완전한 모델 |
| 메모리 사용 | 8.83MB (splat buffer) | 3.81MB |

**간헐적 45 FPS 구간**: visionOS compositor의 frame pacing에 의한 정상 동작. GPU가 11ms 데드라인을 약간 초과하면 자동으로 다음 tier(90/2 = 45 FPS)로 내림. 렌더링 자체의 문제 아님.

---

## 현재 적용된 최적화 전체 목록

떨림 이슈 해결 과정에서 시도한 최적화 중 최종적으로 코드에 남아있는 항목들.

### 핵심 (제거 불가)

| # | 최적화 | 파일 | 설명 |
|---|--------|------|------|
| 1 | **Scale-based Pruning** | `SplatSceneRenderer.swift` | PLY 로드 시 볼륨(sx×sy×sz) 기준 가장 작은 splats 제거하여 500K로 제한. **떨림 해결의 결정적 원인** |
| 2 | **Frustum Culling** | `SplatSorter.swift` | CPU sort 단계에서 VP matrix로 frustum 밖 splats 제거. 부분 시야에서 50-65% culled |
| 3 | **Frustum Culling Warmup** | `SplatSorter.swift` | 15회 sort warmup + 최소 5% visible 검증. 초기 VP matrix 부정확으로 인한 모델 사라짐 방지 |
| 4 | **Shader Frustum Check** | `SplatProcessing.metal` | vertex shader에서 SH/covariance 계산 전 early cull |
| 5 | **Spatial Events API** | `SplatSceneRenderer.swift` | `onSpatialEvent`로 핀치 이벤트 수신. HandTrackingProvider 완전 제거 → GPU 오버헤드 해소 |
| 6 | **World Tracking Warmup** | `SplatSceneRenderer.swift` | world tracking `.running` 상태까지 최대 1초 대기 후 render loop 시작 |
| 7 | **encodePresent 항상 호출** | `SplatSceneRenderer.swift` | render 성공/실패 무관하게 모든 drawable에 present. compositor 요구사항 |
| 8 | **VP Matrix Passing** | `SplatRenderer.swift` | 첫 번째 viewport의 viewMatrix/projectionMatrix를 sorter에 전달. frustum culling 전제조건 |
| 9 | **Foveation 활성화** | `SplatConfiguration.swift` | Vision Pro의 foveated rendering 활성화. Apple 권장 설정 |
| 10 | **Sort Completion Logging** | `SplatSceneRenderer.swift` | sort 시간, visible/total, culled% 로깅. 성능 모니터링용 |

### 시도 후 폐기한 최적화

| # | 최적화 | 이유 |
|---|--------|------|
| 1 | Dynamic Render Quality 0.6 | vertex-bound 워크로드라 fragment 해상도 감소 효과 없음. 코드 제거 |
| 2 | SH3 → SH1 다운그레이드 | Scale pruning만으로 90 FPS 달성. SH 다운그레이드는 시각적 품질만 낮추고 FPS 개선 미미. 코드 제거 (SplatChunk의 maxSHDegree 파라미터는 향후 활용 가능성을 위해 유지하되 기본값 SH3 사용) |
| 3 | Opacity Pruning | ml-sharp 출력 PLY에 저 opacity splat 없음 (0 removed). 효과 없어 미적용 |
| 4 | Distance-based Splat Count Cap | 거리 기반 런타임 cap은 절단면을 만들어 모델이 잘려 보임. Scale pruning으로 대체 |

### 시도하지 않은 / 향후 최적화

| 최적화 | 예상 효과 | 비고 |
|--------|----------|------|
| GPU Radix Sort | CPU 70ms → GPU ~1ms | CPU sort는 백그라운드 실행이라 FPS에 직접 영향 없음. 단, sort 지연으로 인한 stale 렌더 문제는 개선 가능 |
| Compute Culling Pass | Sub-pixel + stereo frustum culling on GPU | 현재 CPU frustum culling으로도 부분 시야에서 충분 |
| Tile-based Compute Rasterizer | 기존 raster pipeline 대체 | 대규모 구조 변경 필요 |
| Adaptive maxSplatCount | 실시간 FPS 모니터링으로 cap 조절 | 현재 500K 고정값으로 충분 |

---

## Reference: SplatRenderer Parameters

```swift
public func render(
    viewports: [ViewportDescriptor],
    colorTexture: MTLTexture,
    colorStoreAction: MTLStoreAction,
    depthTexture: MTLTexture?,
    rasterizationRateMap: MTLRasterizationRateMap?,
    renderTargetArrayLength: Int,
    accessTimeout: TimeInterval = 0.1,  // render 접근 대기
    sortTimeout: TimeInterval = 0.1,    // sort 완료 대기
    to commandBuffer: MTLCommandBuffer
) throws -> Bool

public init(
    device: MTLDevice,
    colorFormat: MTLPixelFormat,
    depthFormat: MTLPixelFormat,
    sampleCount: Int = 1,
    maxViewCount: Int = 1,
    maxSimultaneousRenders: Int = 1,
    highQualityDepth: Bool = true,
    writeDepth: Bool = true
)
```
