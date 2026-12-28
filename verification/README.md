# iOS 프로그램적 검증

## 기존 테스트의 검사 연결

테스트 클래스와 메서드 이름으로 실행 대상과 필수 성공 항목을 대조한다. 개별 검사 파일은 기능마다 다르므로 현재 브랜치의 설정을 기준으로 삼는다.

- 개별 설정에서 `-only-testing`과 `requiredTests`를 확인한다. 앱 실행 환경 검사는 [ios.json](ios.json)의 `app-runtime-test`에 있다.
- [통합 설정](ios-migration-all.json)의 `ios-migration-union`에서 같은 이름, 상위 묶음 선택과 제외 조건을 확인한다.
- [이관표](ios-migration-map.json)에서 기존 검사와 통합 검사의 대응, 이름 변경과 종료 항목을 확인한다. 이관 뒤 추가한 테스트의 포함 여부는 현재 통합 설정에서 확인한다.

## 공통 검사 실행

Node 24, Xcode, iPhone 17 Pro iOS 26.2 Simulator와 로컬 Development 설정이 필요하다. Firebase와 Kakao의 준비 방법은 [개발 환경 안내](../README.md)를 따른다.

통합 검사에서 사진 저장을 검증하려면 전용 시뮬레이터의 Development 앱에 사진 추가 권한이 필요하다. [사진 저장 테스트](../OutPickTests/PhotoLibraryOriginalIntegrationTests.swift)는 권한이 없으면 건너뛴다. 같은 이름의 기기가 여러 대이면 검사 대상이 전용 기기인지 먼저 확인한다.

```sh
node tools/verification-gate/gate.mjs --project . --config verification/ios-migration-all.json
node tools/verification-gate/gate.mjs --project . --config verification/repository-integrity.json
node tools/verification-gate/gate.mjs --project . --config verification/secrets.json
```

[게이트 사용법](../tools/verification-gate/README.md)에 따라 해당 HEAD와 입력 지문의 `output/verification/{실행 ID}/summary.json` 및 원본 로그를 확인한다. 실제 Chrome과 Safari에서의 동작, Google과 Kakao 로그인은 수동 QA로 확인한다.

## 검사별 준비

- 계약이나 공용 도구는 원본과 manifest의 해시를 대조한다. [계약 변경 기준](../contracts/README.md)을 따른다.
- 민감정보 검사는 `.local/tools/gitleaks`를 [고정 버전과 체크섬](../tools/security/gitleaks-lock.json)에 맞춰 준비한다. `.local/security-policy.json`에 version=1, forbiddenValues와 검토한 allowedBinaryPrefixes를 지정한다. 값은 로그나 커밋에 남기지 않는다. 작업 트리, index와 전송할 커밋을 검사한다. 이력 검사는 [민감정보 검사 설정](secrets.json)의 `--ref`에 지정한 이관 후 커밋 범위를 적용한다.
- 브랜드 운영, 관리자 기능 이관, 기기 QA는 [브랜드 검증 절차](brand-operations.md)를 확인한다.
