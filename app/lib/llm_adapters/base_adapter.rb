module LlmAdapters
  class BaseAdapter
    def chat(system_prompt:, messages:, model: nil)
      raise NotImplementedError, "#{self.class}#chat not implemented"
    end

    def create_message(body, timeout: nil, betas: [])
      raise NotImplementedError, "#{self.class}#create_message not implemented"
    end
  end
end
