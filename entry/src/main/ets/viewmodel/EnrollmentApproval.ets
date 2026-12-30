import { ConfirmDialogConfig } from '../components/dialogs/ConfirmDialog';
import { EnrollmentUiResult } from '../service/easytier/EasyTierTypes';

/** 仅统一短码核对提示。重试由调用方保留原配对模式和任务有效性检查。 */
export function enrollmentApproval(result: EnrollmentUiResult, retry: () => void,
  later: () => void = () => {}): ConfirmDialogConfig | null {
  if (result.state !== 'approval' || !result.approvalCode) return null;
  return {
    title: '允许此设备异地直连',
    message: `请在主机的 Foundation Sunshine 本地面板核对设备并批准，核对码 ${result.approvalCode}。开通前请保持同一局域网。`,
    confirmButton: { text: '我已完成授权', onClick: retry },
    cancelButton: { text: '稍后', onClick: later }
  };
}
