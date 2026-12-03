import { formBindingData, FormExtensionAbility, formInfo, formProvider } from '@kit.FormKit';
import { Want } from '@kit.AbilityKit';
import {
  createDesktopWidgetFormData,
  DesktopWidgetFormRegistration,
  getDesktopWidgetFormRegistration,
  registerDesktopWidgetForm,
  removeDesktopWidgetForm,
  TODAY_SCHEDULE_FORM,
  UPCOMING_SCHEDULE_FORM,
  WEEK_SCHEDULE_FORM,
} from './DesktopWidgetSnapshotStore';

export default class DesktopWidgetFormAbility extends FormExtensionAbility {
  onAddForm(want: Want): formBindingData.FormBindingData {
    const parameters = want.parameters;
    const rawName = parameters?.[formInfo.FormParam.NAME_KEY];
    const formName = rawName === WEEK_SCHEDULE_FORM
      ? WEEK_SCHEDULE_FORM
      : rawName === UPCOMING_SCHEDULE_FORM
        ? UPCOMING_SCHEDULE_FORM
        : TODAY_SCHEDULE_FORM;
    const rawId = parameters?.[formInfo.FormParam.IDENTITY_KEY];
    const rawDimension = parameters?.[formInfo.FormParam.DIMENSION_KEY];
    const formId = typeof rawId === 'string' ? rawId : '';
    const dimension = typeof rawDimension === 'number'
      ? rawDimension
      : formName === WEEK_SCHEDULE_FORM
        ? 4
        : formName === UPCOMING_SCHEDULE_FORM
          ? 3
          : 2;

    if (formId.length > 0) {
      try {
        registerDesktopWidgetForm(this.context.filesDir, {
          formId: formId,
          formName: formName,
          dimension: dimension,
        });
      } catch (diagnosticError) {
        console.error('[DesktopWidgetFormAbility]', 'onAddForm register failed', diagnosticError);
        // The form still renders its initial local state if registry persistence fails.
      }
    }
    return createDesktopWidgetFormData(
      this.context.filesDir,
      formName,
      dimension,
    );
  }

  onUpdateForm(formId: string, wantParams?: Record<string, Object>): void {
    const rawDimension = wantParams?.[formInfo.FormParam.DIMENSION_KEY];
    const dimension = typeof rawDimension === 'number' ? rawDimension : null;
    const rawName = wantParams?.[formInfo.FormParam.NAME_KEY];
    const requestedName = typeof rawName === 'string' ? rawName : null;
    const registration = this.resolveRegistration(formId, dimension, requestedName);
    const data = createDesktopWidgetFormData(
      this.context.filesDir,
      registration.formName,
      registration.dimension,
    );
    formProvider.updateForm(formId, data).catch((diagnosticError: Object) => {
      console.error('[DesktopWidgetFormAbility]', 'onUpdateForm failed', diagnosticError);
    });
  }

  private resolveRegistration(
    formId: string,
    dimension: number | null,
    requestedName: string | null,
  ): DesktopWidgetFormRegistration {
    const stored = getDesktopWidgetFormRegistration(
      this.context.filesDir,
      formId,
    );
    if (stored === null) {
      const recoveredDimension = dimension === null ? 2 : dimension;
      const recoveredFormName = requestedName === WEEK_SCHEDULE_FORM ||
        requestedName === UPCOMING_SCHEDULE_FORM ||
        requestedName === TODAY_SCHEDULE_FORM
        ? requestedName
        : (recoveredDimension >= 4 ? WEEK_SCHEDULE_FORM : TODAY_SCHEDULE_FORM);
      const recovered: DesktopWidgetFormRegistration = {
        formId: formId,
        formName: recoveredFormName,
        dimension: recoveredDimension,
      };
      try {
        registerDesktopWidgetForm(this.context.filesDir, recovered);
      } catch (diagnosticError) {
        console.error('[DesktopWidgetFormAbility]', 'resolveRegistration persist failed', diagnosticError);
        // Rendering still proceeds; the next update retries persistence.
      }
      return recovered;
    }
    if (dimension === null || dimension === stored.dimension) return stored;

    const resized: DesktopWidgetFormRegistration = {
      formId: stored.formId,
      formName: stored.formName,
      dimension: dimension,
    };
    try {
      registerDesktopWidgetForm(this.context.filesDir, resized);
    } catch (diagnosticError) {
      console.error('[DesktopWidgetFormAbility]', 'onResize persist failed', diagnosticError);
      // A resize still receives the latest snapshot even if its size cannot be saved.
    }
    return resized;
  }

  onRemoveForm(formId: string): void {
    try {
      removeDesktopWidgetForm(this.context.filesDir, formId);
    } catch (diagnosticError) {
      console.error('[DesktopWidgetFormAbility]', 'onRemoveForm failed', diagnosticError);
      // A stale form ID is ignored; the registry is only used for best-effort refresh.
    }
  }
}
