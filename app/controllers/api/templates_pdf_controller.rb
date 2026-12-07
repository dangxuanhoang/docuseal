# frozen_string_literal: true

# Bổ sung cho bản DocuSeal mã nguồn mở: tạo mẫu (template) từ file PDF kèm vị trí vùng ký qua API.
# Cùng hợp đồng với endpoint "POST /api/templates/pdf" trong tài liệu API (bản Pro), để ứng dụng QLCTĐT dùng được cả hai.
#
#   POST /api/templates/pdf   (header X-Auth-Token)
#   { "name": "...", "folder_name": "...",
#     "documents": [ { "name": "x.pdf", "file": "<base64>",
#                      "fields": [ { "name": "Chữ ký", "role": "Biên soạn", "type": "signature", "required": true,
#                                    "areas": [ { "x": 0.1, "y": 0.8, "w": 0.25, "h": 0.06, "page": 3 } ] } ] } ] }
#
# x, y, w, h chuẩn hóa 0–1 theo kích thước trang (gốc ở góc trên trái); page đếm từ 1.
module Api
  class TemplatesPdfController < ApiBaseController
    MAX_PDF_SIZE = 25.megabytes
    MAX_FIELDS = 60
    FIELD_TYPES = %w[signature initials text date datenow checkbox].freeze

    def create
      authorize!(:create, Template)

      data = params.to_unsafe_h
      docs_in = Array.wrap(data[:documents]).select { |d| d.is_a?(Hash) }

      raise Params::BaseValidator::InvalidParameterError, 'documents is required' if docs_in.blank?

      files = docs_in.each_with_index.map { |d, i| build_pdf_file(d, i) }

      template = Template.new(account: current_account,
                              author: current_user,
                              name: data[:name].to_s.strip.presence || FilenameUtils.basename(files.first.original_filename))
      template.folder = TemplateFolders.find_or_create_by_name(current_user, data[:folder_name])

      Templates.maybe_assign_access(template)

      Template.transaction do
        template.save!

        documents, = Templates::CreateAttachments.call(template, { files: })

        raise Params::BaseValidator::InvalidParameterError, 'Invalid PDF' if documents.size != docs_in.size

        template.schema = documents.map do |doc|
          { attachment_uuid: doc.uuid, name: FilenameUtils.basename(doc.blob[:filename]) }
        end

        submitters, fields = build_submitters_and_fields(docs_in, documents)

        template.submitters = submitters
        template.fields = fields

        template.save!
      end

      WebhookUrls.enqueue_events(template, 'template.created')

      SearchEntries.enqueue_reindex(template)

      render json: Templates::SerializeForApi.call(template)
    rescue Templates::CreateAttachments::PdfEncrypted
      render json: { error: 'PDF is password protected' }, status: :unprocessable_content
    rescue Templates::CreateAttachments::InvalidFileType
      render json: { error: 'Only PDF files are accepted' }, status: :unprocessable_content
    end

    private

    def build_pdf_file(doc, index)
      raw = Base64.decode64(doc[:file].to_s)

      if raw.bytesize.zero? || raw.bytesize > MAX_PDF_SIZE || !raw.byteslice(0, 1024).to_s.include?('%PDF-')
        raise Params::BaseValidator::InvalidParameterError, "documents[#{index}].file must be a base64 PDF (max 25 MB)"
      end

      tempfile = Tempfile.new(['upload', '.pdf'])
      tempfile.binmode
      tempfile.write(raw)
      tempfile.rewind

      filename = doc[:name].to_s.tr('/', '-').presence || "document-#{index + 1}.pdf"
      filename += '.pdf' unless filename.downcase.end_with?('.pdf')

      ActionDispatch::Http::UploadedFile.new(tempfile:, filename:, type: Templates::CreateAttachments::PDF_CONTENT_TYPE)
    end

    def build_submitters_and_fields(docs_in, documents)
      submitters = []
      fields = []

      Array.wrap(params[:roles]).each { |role| submitter_uuid_for(submitters, role.to_s) }

      docs_in.each_with_index do |doc, index|
        Array.wrap(doc[:fields]).each do |field|
          next unless field.is_a?(Hash)

          raise Params::BaseValidator::InvalidParameterError, 'Too many fields' if fields.size >= MAX_FIELDS

          type = field[:type].to_s.presence || 'text'

          raise Params::BaseValidator::InvalidParameterError, "Unsupported field type: #{type}" unless type.in?(FIELD_TYPES)

          areas = Array.wrap(field[:areas]).filter_map do |area|
            build_area(area, documents[index])
          end

          fields << {
            'uuid' => SecureRandom.uuid,
            'submitter_uuid' => submitter_uuid_for(submitters, field[:role].to_s),
            'name' => field[:name].to_s,
            'type' => type,
            'required' => field[:required] != false,
            'preferences' => {},
            'areas' => areas
          }
        end
      end

      [submitters, fields]
    end

    def submitter_uuid_for(submitters, role)
      role = 'First Party' if role.blank?

      submitter = submitters.find { |e| e['name'] == role }
      submitter ||= { 'name' => role, 'uuid' => SecureRandom.uuid }.tap { |e| submitters << e }

      submitter['uuid']
    end

    def build_area(area, document)
      return unless area.is_a?(Hash)

      x, y, w, h = %i[x y w h].map { |k| Float(area[k]) }

      unless x.between?(0, 1) && y.between?(0, 1) && w.positive? && h.positive? && (x + w) <= 1.001 && (y + h) <= 1.001
        raise Params::BaseValidator::InvalidParameterError, 'Area x, y, w, h must be normalized to 0..1'
      end

      page = Integer(area[:page] || 1)

      raise Params::BaseValidator::InvalidParameterError, 'Area page starts from 1' if page < 1

      { 'x' => x, 'y' => y, 'w' => w, 'h' => h, 'page' => page - 1, 'attachment_uuid' => document.uuid }
    rescue ArgumentError, TypeError
      raise Params::BaseValidator::InvalidParameterError, 'Area x, y, w, h, page must be numbers'
    end
  end
end
